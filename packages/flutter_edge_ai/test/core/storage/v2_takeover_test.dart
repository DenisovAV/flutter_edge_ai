// Install storage v2, PR 2c: a model 2.8 installed, installed again from the
// same source on 2.9, takes over its 2.8 copy (moved into its installation,
// not downloaded), even while it is the active model and under an expected
// size; an active identity that names no installation is restored from the
// one installation of its role listing its names; and at start a 2.8 record
// of a name install storage v2 holds goes.
//
// Run: flutter test test/core/storage/v2_takeover_test.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/platform/mobile_service_factory.dart'
    show legacyCopyOf;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_root.dart'
    show v2FilePath;
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart';
import 'package:flutter_edge_ai/src/model_management/utils/local_file_io.dart'
    show debugBundledResourcesAreCopies;
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;

import '../../support/temp_path_provider.dart';
import '../../support/v2_invariants.dart';
import '../../support/v2_test_root.dart';

/// Over the 1 MiB core requires of a model file.
final _bytes = Uint8List(1024 * 1024 + 16);

/// One role's network install from `https://a.example/`, with an expected
/// size on each file when [expect] (as a catalog install has).
final class _Role {
  const _Role(this.label, this.install, {this.expects = true});
  final String label;
  final Future<ModelSpec> Function({required bool expect}) install;

  /// Whether its builder takes an expected size.
  final bool expects;
}

ModelSpec? _activeOf(String label) {
  final m = FlutterEdgeAiPlugin.instance.modelManager;
  return switch (label) {
    'inference' => m.activeInferenceModel,
    'embedding' => m.activeEmbeddingModel,
    'stt' => m.activeSttModel,
    _ => m.activeTtsModel,
  };
}

final _roles = <_Role>[
  _Role(
    'inference',
    ({required expect}) async =>
        (await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
                .fromNetwork(
                  'https://a.example/m.task',
                  expectedSize: expect ? _bytes.length : null,
                )
                .install())
            .spec,
  ),
  _Role(
    'embedding',
    ({required expect}) async =>
        (await FlutterEdgeAi.installEmbedder()
                .modelFromNetwork(
                  'https://a.example/e.tflite',
                  expectedSize: expect ? _bytes.length : null,
                )
                .tokenizerFromNetwork(
                  'https://a.example/e.json',
                  filename: 'e.json',
                  expectedSize: expect ? _bytes.length : null,
                )
                .install())
            .spec,
  ),
  _Role(
    'stt',
    ({required expect}) async =>
        (await FlutterEdgeAi.installStt()
                .modelFromNetwork(
                  'https://a.example/s.tflite',
                  expectedSize: expect ? _bytes.length : null,
                )
                .tokenizerFromNetwork(
                  'https://a.example/s.json',
                  expectedSize: expect ? _bytes.length : null,
                )
                .ofType(SttModelType.moonshine)
                .install())
            .spec,
  ),
  _Role(
    'tts',
    ({required expect}) async =>
        (await FlutterEdgeAi.installTts()
                .fromNetwork('https://a.example/matcha/')
                .ofType(TtsModelType.matcha)
                .install())
            .spec,
    expects: false,
  ),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FlutterEdgeAiPlugin previous;

  Future<void> restart({bool v2 = true}) async {
    ServiceRegistry.reset();
    ServiceRegistry.debugInstallStorageV2 = v2;
    FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
    await ServiceRegistry.initialize(downloadService: _Downloads());
    await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
  }

  setUp(() async {
    await useTempPathProvider();
    // Runs before the temporary paths go (tear-downs run last first).
    addTearDown(expectStorageInvariants);
    SharedPreferences.setMockInitialValues({});
    previous = FlutterEdgeAiPlugin.instance;
  });

  tearDown(() {
    _Downloads.count = 0;
    _Downloads.failing.clear();
    _Downloads.stalled.clear();
    _Downloads.cancelled.clear();
    _Downloads.failAfterCancel = false;
    ServiceRegistry.debugInstallStorageV2 = true;
    FlutterEdgeAiPlugin.instance = previous;
    ServiceRegistry.reset();
  });

  /// Where [spec]'s files are now, by name.
  Future<Map<String, String>> pathsOf(ModelSpec spec) async => {
    for (final f in spec.files)
      f.filename: await FlutterEdgeAi.getModelPath(f.filename),
  };

  /// The model installed by 2.8 (its record, core's copy, its identity),
  /// then a 2.9 start with it active.
  Future<Map<String, String>> installedBy28(_Role role) async {
    await restart(v2: false);
    final spec = await role.install(expect: false);
    final copies = await pathsOf(spec);
    for (final path in copies.values) {
      expect(p.isWithin(await testV2Root(), path), isFalse, reason: path);
      expect(File(path).existsSync(), isTrue, reason: path);
    }
    await restart();
    expect(_activeOf(role.label), isNotNull, reason: 'the 2.8 model active');
    return copies;
  }

  for (final role in _roles) {
    group(role.label, () {
      test('installed again from its source, a model 2.8 installed takes '
          'over its copy: nothing downloaded, the 2.8 record gone, the copy '
          'moved into its installation', () async {
        final copies = await installedBy28(role);
        _Downloads.count = 0;

        final spec = await role.install(expect: false);

        expect(_Downloads.count, 0, reason: 'no download');
        final legacy = SharedPreferencesModelRepository();
        for (final MapEntry(key: name, value: at) in (await pathsOf(
          spec,
        )).entries) {
          expect(p.isWithin(await testV2Root(), at), isTrue, reason: name);
          expect(File(at).existsSync(), isTrue, reason: name);
          expect(File(copies[name]!).existsSync(), isFalse, reason: name);
          expect(await legacy.loadModel(name), isNull, reason: name);
        }
      });

      test(
        'under an expected size, while the 2.8 model is active (a '
        'catalog install over it, gate A): installs and replaces it',
        skip: role.expects
            ? false
            : 'the builder takes no expected size: nothing is refused',
        () async {
          await installedBy28(role);
          _Downloads.count = 0;

          await role.install(expect: true);

          expect(_Downloads.count, 0);
          for (final f in _activeOf(role.label)!.files) {
            expect(
              p.isWithin(
                await testV2Root(),
                await FlutterEdgeAi.getModelPath(f.filename),
              ),
              isTrue,
              reason: f.filename,
            );
          }
        },
      );

      test('an active identity that names no installation is restored from '
          'the one installation of its role listing its names', () async {
        await installedBy28(role);
        await role.install(expect: false);
        // As 2.8 wrote it: no installation id.
        await _dropInstallationId(role.label);

        await restart();

        final active = _activeOf(role.label);
        expect(active, isNotNull);
        for (final f in active!.files) {
          final source = f.source as FileSource;
          expect(
            p.isWithin(await testV2Root(), source.path),
            isTrue,
            reason: f.filename,
          );
        }
      });
    });
  }

  test('install(activate: false) over the active 2.8 model: after a restart '
      'the active model is restored from the new installation', () async {
    await installedBy28(_roles.first);

    final copies = await pathsOf(
      FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel!,
    );
    _Downloads.count = 0;
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('https://a.example/m.task').install(activate: false);
    // The active model keeps its file: not taken over, downloaded.
    expect(_Downloads.count, 1);
    expect(File(copies['m.task']!).existsSync(), isTrue);
    await restart();

    final source =
        FlutterEdgeAiPlugin
                .instance
                .modelManager
                .activeInferenceModel!
                .files
                .single
                .source
            as FileSource;
    expect(p.isWithin(await testV2Root(), source.path), isTrue);
  });

  test('install(activate: false) from another source over the active 2.8 '
      'model (review C1) is refused: after a restart the active model is '
      'still the 2.8 one, on its own bytes', () async {
    final copies = await installedBy28(_roles.first);
    final legacy = SharedPreferencesModelRepository();

    // Refused before anything is written: the active model keeps its name.
    await expectLater(
      FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
      ).fromNetwork('https://b.example/m.task').install(activate: false),
      throwsA(isA<StateError>()),
    );
    await restart();

    final source =
        FlutterEdgeAiPlugin
                .instance
                .modelManager
                .activeInferenceModel!
                .files
                .single
                .source
            as FileSource;
    expect(source.path, copies['m.task']);
    expect(File(copies['m.task']!).existsSync(), isTrue);
    expect(await legacy.loadModel('m.task'), isNotNull);
  });

  test(
    'an install that fails after deciding a takeover (another file\'s '
    'download refused) leaves the 2.8 copy and its record where they were',
    () async {
      final copies = await installedBy28(_roles[1]);
      _Downloads.failing.add('https://c.example/e.json');
      _Downloads.count = 0;

      await expectLater(
        FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://a.example/e.tflite')
            .tokenizerFromNetwork(
              'https://c.example/e.json',
              filename: 'e.json',
            )
            .install(),
        throwsA(anything),
      );

      expect(_Downloads.count, 1, reason: 'only the tokenizer was tried');
      expect(File(copies['e.tflite']!).existsSync(), isTrue);
      expect(
        await SharedPreferencesModelRepository().loadModel('e.tflite'),
        isNotNull,
      );
    },
  );

  test('from another source, a 2.8 copy is not taken over: downloaded, and '
      'the copy goes with its record after the publish', () async {
    final copies = await installedBy28(_roles.first);
    _Downloads.count = 0;

    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('https://b.example/m.task').install();

    expect(_Downloads.count, 1);
    expect(File(copies['m.task']!).existsSync(), isFalse);
  });

  /// A 2.8 record of `m.task` from `https://a.example/m.task` of
  /// [recorded] bytes, with core's copy of [onDisk] bytes.
  Future<File> legacyRecord({
    required int recorded,
    required int onDisk,
    String id = 'm.task',
    ModelSource? source,
    DateTime? installedAt,
  }) async {
    await SharedPreferencesModelRepository().saveModel(
      repo.ModelInfo(
        id: id,
        source: source ?? ModelSource.network('https://a.example/m.task'),
        installedAt: installedAt ?? DateTime.utc(2026, 12),
        sizeBytes: recorded,
        type: repo.ModelType.inference,
        hasLoraWeights: false,
      ),
    );
    return File(
        await ServiceRegistry.instance.fileSystemService.getReadTargetPath(
          'm.task',
        ),
      )
      ..createSync(recursive: true)
      ..writeAsBytesSync(Uint8List(onDisk));
  }

  Future<void> installM({int? expectedSize}) async =>
      FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
          .fromNetwork('https://a.example/m.task', expectedSize: expectedSize)
          .install();

  test('a 2.8 copy of another size than its record is not taken over: '
      'downloaded', () async {
    await restart();
    await legacyRecord(recorded: _bytes.length, onDisk: _bytes.length + 1);
    _Downloads.count = 0;

    await installM();

    expect(_Downloads.count, 1);
  });

  test('a 2.8 copy of another size than expected is not taken over: '
      'downloaded', () async {
    await restart();
    final small = _bytes.length + 1;
    await legacyRecord(recorded: small, onDisk: small);
    _Downloads.count = 0;

    await installM(expectedSize: _bytes.length);

    expect(_Downloads.count, 1);
  });

  test('a 2.8 copy another 2.8 record shares is not taken over (an Android '
      'bundled resource named as a download)', () async {
    debugBundledResourcesAreCopies = true;
    addTearDown(() => debugBundledResourcesAreCopies = null);
    await restart();
    final copy = await legacyRecord(
      recorded: _bytes.length,
      onDisk: _bytes.length,
    );
    await legacyRecord(
      recorded: _bytes.length,
      onDisk: _bytes.length,
      id: 'other',
      source: ModelSource.bundled('m.task'),
    );
    _Downloads.count = 0;

    await installM();

    expect(_Downloads.count, 1);
    expect(copy.existsSync(), isTrue, reason: 'the other record reads it');
  });

  test('an identity that names no installation is not restored when two '
      'installations of its role list its names', () async {
    await installedBy28(_roles.first);
    await installM();
    // A second installation of the name (as a replacement a process death
    // interrupted leaves it): its manifest and file.
    final other = InstallationDraft.of(
      InferenceModelSpec(
        name: 'm',
        modelSource: ModelSource.network('https://b.example/m.task'),
        modelType: ModelType.gemmaIt,
      ),
    );
    await ManifestStore(SharedPreferencesInstallStateStore()).put(
      other.manifest(
        sizes: {'m.task': _bytes.length},
        installedAt: DateTime.utc(2026, 12),
      ),
    );
    File(v2FilePath(await testV2Root(), other.installationId, 'm.task'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(_bytes);
    await _dropInstallationId('inference');

    await restart();

    expect(
      FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel,
      isNull,
    );
  });

  test(
    'a downgrade\'s install of the name from another source (after the v2 install) '
    'keeps its 2.8 record and copy, and its identity is never restored '
    'onto the v2 model (nothing goes by the clock)',
    () async {
      await restart();
      await installM();
      final v2File = File(await FlutterEdgeAi.getModelPath('m.task'));
      final other = await legacyRecord(
        recorded: _bytes.length,
        onDisk: _bytes.length,
        source: ModelSource.network('https://b.example/m.task'),
        installedAt: DateTime.utc(2100),
      );
      await _dropInstallationId('inference');

      for (var start = 0; start < 2; start++) {
        await restart();
        expect(
          FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel,
          isNull,
          reason: 'start $start',
        );
      }
      expect(other.existsSync(), isTrue);
      expect(v2File.existsSync(), isTrue);
      keptLegacyBeside.add('m.task');
    },
  );

  test(
    'a downgrade\'s install of the name from another source (with an older clock) '
    'keeps its 2.8 record and copy, and its identity is never restored '
    'onto the v2 model (nothing goes by the clock)',
    () async {
      await restart();
      await installM();
      final v2File = File(await FlutterEdgeAi.getModelPath('m.task'));
      final other = await legacyRecord(
        recorded: _bytes.length,
        onDisk: _bytes.length,
        source: ModelSource.network('https://b.example/m.task'),
        installedAt: DateTime.utc(2000),
      );
      await _dropInstallationId('inference');

      for (var start = 0; start < 2; start++) {
        await restart();
        expect(
          FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel,
          isNull,
          reason: 'start $start',
        );
      }
      expect(other.existsSync(), isTrue);
      expect(v2File.existsSync(), isTrue);
      keptLegacyBeside.add('m.task');
    },
  );

  test('at start, of one installation\'s 2.8 records the same-source one '
      'goes and another source\'s stays; the installation stays', () async {
    await restart();
    final spec = await _roles[1].install(expect: false);
    final v2Paths = await pathsOf(spec);
    final legacy = SharedPreferencesModelRepository();
    final copies = <String, File>{};
    for (final (name, url) in [
      ('e.tflite', 'https://a.example/e.tflite'),
      ('e.json', 'https://c.example/e.json'),
    ]) {
      await legacy.saveModel(
        repo.ModelInfo(
          id: name,
          source: ModelSource.network(url),
          installedAt: DateTime.utc(2100),
          sizeBytes: _bytes.length,
          type: repo.ModelType.embedding,
          hasLoraWeights: false,
        ),
      );
      copies[name] =
          File(
              await ServiceRegistry.instance.fileSystemService
                  .getReadTargetPath(name),
            )
            ..createSync(recursive: true)
            ..writeAsBytesSync(_bytes);
    }

    await restart();

    expect(await legacy.loadModel('e.tflite'), isNull);
    expect(copies['e.tflite']!.existsSync(), isFalse);
    expect(await legacy.loadModel('e.json'), isNotNull);
    expect(copies['e.json']!.existsSync(), isTrue);
    keptLegacyBeside.add('e.json');
    for (final path in v2Paths.values) {
      expect(File(path).existsSync(), isTrue, reason: path);
    }
  });

  test('at start, a same-source 2.8 record of another role under a name an '
      'installation lists stays (another model\'s file)', () async {
    await restart();
    await installM();
    final copy = await legacyRecord(
      recorded: _bytes.length,
      onDisk: _bytes.length,
    );
    // The same name and source, recorded for an embedder.
    final prefs = await SharedPreferences.getInstance();
    final record = jsonDecode(prefs.getString('model_m.task')!) as Map;
    await prefs.setString(
      'model_m.task',
      jsonEncode({...record, 'type': 'ModelType.embedding'}),
    );

    await restart();

    expect(
      await SharedPreferencesModelRepository().loadModel('m.task'),
      isNotNull,
    );
    expect(copy.existsSync(), isTrue);
    keptLegacyBeside.add('m.task');
  });

  test('a 2.8 copy of another role is not taken over (downloaded); the 2.8 '
      'record goes after the publish, as #957\'s forget takes it', () async {
    await restart();
    final copy = await legacyRecord(
      recorded: _bytes.length,
      onDisk: _bytes.length,
    );
    // The same name and source, recorded for an embedder.
    final prefs = await SharedPreferences.getInstance();
    final record = jsonDecode(prefs.getString('model_m.task')!) as Map;
    await prefs.setString(
      'model_m.task',
      jsonEncode({...record, 'type': 'ModelType.embedding'}),
    );
    _Downloads.count = 0;

    await installM();

    expect(_Downloads.count, 1, reason: 'not taken over');
    expect(copy.existsSync(), isFalse);
    expect(
      await SharedPreferencesModelRepository().loadModel('m.task'),
      isNull,
    );
  });

  group('another model\'s 2.8 record kept beside an installation of the '
      'name (review I-A)', () {
    final specA = InferenceModelSpec(
      name: 'm',
      modelSource: ModelSource.network('https://a.example/m.task'),
      modelType: ModelType.gemmaIt,
    );
    final specB = InferenceModelSpec(
      name: 'm',
      modelSource: ModelSource.network('https://b.example/m.task'),
      modelType: ModelType.gemmaIt,
    );
    Future<(File, File)> both() async {
      await restart();
      await installM();
      final v2File = File(await FlutterEdgeAi.getModelPath('m.task'));
      final other = await legacyRecord(
        recorded: _bytes.length,
        onDisk: _bytes.length,
        source: ModelSource.network('https://b.example/m.task'),
      );
      return (v2File, other);
    }

    test('the uninstall of the v2 model leaves the other model\'s 2.8 copy '
        'and record', () async {
      final (v2File, other) = await both();

      await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(specA);

      expect(v2File.existsSync(), isFalse);
      expect(other.existsSync(), isTrue);
      expect(
        await SharedPreferencesModelRepository().loadModel('m.task'),
        isNotNull,
      );
    });

    test('the uninstall of the other model reaches its 2.8 copy and leaves '
        'the v2 installation', () async {
      final (v2File, other) = await both();

      await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(specB);

      expect(other.existsSync(), isFalse);
      expect(
        await SharedPreferencesModelRepository().loadModel('m.task'),
        isNull,
      );
      expect(v2File.existsSync(), isTrue);
    });

    test('the uninstall of the v2 model leaves a same-source 2.8 record of '
        'another role (review M-B)', () async {
      await restart();
      await installM();
      final copy = await legacyRecord(
        recorded: _bytes.length,
        onDisk: _bytes.length,
      );
      final prefs = await SharedPreferences.getInstance();
      final record = jsonDecode(prefs.getString('model_m.task')!) as Map;
      await prefs.setString(
        'model_m.task',
        jsonEncode({...record, 'type': 'ModelType.embedding'}),
      );

      await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(specA);

      expect(copy.existsSync(), isTrue);
      expect(
        await SharedPreferencesModelRepository().loadModel('m.task'),
        isNotNull,
      );
    });

    Future<File> otherRoleRecord({
      String url = 'https://a.example/m.task',
    }) async {
      final copy = await legacyRecord(
        recorded: _bytes.length,
        onDisk: _bytes.length,
        source: ModelSource.network(url),
      );
      final prefs = await SharedPreferences.getInstance();
      final record = jsonDecode(prefs.getString('model_m.task')!) as Map;
      await prefs.setString(
        'model_m.task',
        jsonEncode({...record, 'type': 'ModelType.embedding'}),
      );
      return copy;
    }

    test('the uninstall of the v2 model by a spec whose URL changed still '
        'finds its installation beside another role\'s 2.8 record', () async {
      await restart();
      await installM();
      final v2File = File(await FlutterEdgeAi.getModelPath('m.task'));
      final copy = await otherRoleRecord();

      await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(
        InferenceModelSpec(
          name: 'm',
          modelSource: ModelSource.network('https://moved.example/m.task'),
          modelType: ModelType.gemmaIt,
        ),
      );

      expect(v2File.existsSync(), isFalse);
      expect(copy.existsSync(), isTrue, reason: 'another role\'s');
    });

    test('the uninstall of a hidden 2.8 model of another role takes it, '
        'though the active v2 model reads the installation\'s file of the '
        'name', () async {
      await restart();
      await installM();
      final v2File = File(await FlutterEdgeAi.getModelPath('m.task'));
      final copy = await otherRoleRecord(url: 'https://b.example/m.task');

      await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(
        EmbeddingModelSpec(
          name: 'm',
          modelSource: ModelSource.network('https://b.example/m.task'),
          tokenizerSource: ModelSource.network('https://b.example/t.json'),
        ),
      );

      expect(copy.existsSync(), isFalse);
      expect(
        await SharedPreferencesModelRepository().loadModel('m.task'),
        isNull,
      );
      expect(v2File.existsSync(), isTrue);
    });

    test('a downgrade\'s model, installed again from its source on 2.9, '
        'takes its 2.8 copy over and replaces the v2 model', () async {
      final (v2File, other) = await both();
      _Downloads.count = 0;

      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
      ).fromNetwork('https://b.example/m.task').install();

      expect(_Downloads.count, 0);
      expect(other.existsSync(), isFalse, reason: 'moved in');
      expect(v2File.existsSync(), isFalse, reason: 'replaced');
      expect(
        await SharedPreferencesModelRepository().loadModel('m.task'),
        isNull,
      );
      expect(
        p.isWithin(
          await testV2Root(),
          await FlutterEdgeAi.getModelPath('m.task'),
        ),
        isTrue,
      );
    });
  });

  group('the manager API installs network specs through install storage v2 '
      '(seam rule B)', () {
    final specA = InferenceModelSpec(
      name: 'm',
      modelSource: ModelSource.network('https://a.example/m.task'),
      modelType: ModelType.gemmaIt,
    );
    final specB = InferenceModelSpec(
      name: 'm',
      modelSource: ModelSource.network('https://b.example/m.task'),
      modelType: ModelType.gemmaIt,
    );
    final installs = <String, Future<void> Function(ModelSpec spec)>{
      'ensureModelReadyFromSpec': (spec) => FlutterEdgeAiPlugin
          .instance
          .modelManager
          .ensureModelReadyFromSpec(spec),
      'downloadModel': (spec) =>
          FlutterEdgeAiPlugin.instance.modelManager.downloadModel(spec),
      'downloadModelWithProgress': (spec) async {
        final events = await FlutterEdgeAiPlugin.instance.modelManager
            .downloadModelWithProgress(spec)
            .toList();
        expect(events.last.currentFileProgress, 100);
      },
    };
    for (final MapEntry(key: what, value: install) in installs.entries) {
      test('$what: files under the v2 root, no 2.8 record, active; another '
          'source replaces it once in place', () async {
        await restart();
        final legacy = SharedPreferencesModelRepository();

        await install(specA);
        final first = File(await FlutterEdgeAi.getModelPath('m.task'));
        expect(p.isWithin(await testV2Root(), first.path), isTrue);
        expect(await legacy.loadModel('m.task'), isNull);
        expect(
          FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel,
          isNotNull,
        );

        await install(specB);
        final second = File(await FlutterEdgeAi.getModelPath('m.task'));
        expect(p.isWithin(await testV2Root(), second.path), isTrue);
        expect(second.path, isNot(first.path));
        expect(first.existsSync(), isFalse, reason: 'replaced');
        expect(await legacy.loadModel('m.task'), isNull);
      });
    }

    test('downloadModel\'s token reaches the download', () async {
      await restart();
      _Downloads.tokens.clear();

      await FlutterEdgeAiPlugin.instance.modelManager.downloadModel(
        specA,
        token: 'secret',
      );

      expect(_Downloads.tokens['https://a.example/m.task'], 'secret');
    });

    test('a cancelled downloadModelWithProgress stops the download and '
        'activates nothing', () async {
      await restart();
      _Downloads.stalled.add('https://a.example/m.task');
      final started = Completer<void>();

      final subscription = FlutterEdgeAiPlugin.instance.modelManager
          .downloadModelWithProgress(specA)
          .listen((_) {
            if (!started.isCompleted) started.complete();
          });
      await started.future;
      await subscription.cancel();

      // The cancel returns once the install has ended: its part is gone.
      final root = Directory(await testV2Root());
      expect(
        root
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.part')),
        isEmpty,
      );
      expect(_Downloads.cancelled, contains('https://a.example/m.task'));
      expect(
        FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel,
        isNull,
      );
      expect(
        await FlutterEdgeAiPlugin.instance.modelManager.isModelInstalled(specA),
        isFalse,
      );
    });

    test('a failed install reports as the 2.8 path did', () async {
      await restart();
      _Downloads.failing.add('https://a.example/m.task');
      final manager = FlutterEdgeAiPlugin.instance.modelManager;

      await expectLater(
        manager.ensureModelReadyFromSpec(specA),
        throwsA(isA<ModelStorageException>()),
      );
      await expectLater(
        manager.downloadModel(specA),
        throwsA(isA<ModelDownloadException>()),
      );
      await expectLater(
        manager.downloadModelWithProgress(specA).drain<void>(),
        throwsA(isA<ModelDownloadException>()),
      );
      expect(manager.activeInferenceModel, isNull);
    });

    group('the replace policy', () {
      final specO = InferenceModelSpec(
        name: 'o',
        modelSource: ModelSource.network('https://a.example/o.task'),
        modelType: ModelType.gemmaIt,
      );
      final replacing = InferenceModelSpec(
        name: 'm',
        modelSource: ModelSource.network('https://a.example/m.task'),
        modelType: ModelType.gemmaIt,
        replacePolicy: ModelReplacePolicy.replace,
      );
      final manager = () => FlutterEdgeAiPlugin.instance.modelManager;

      /// A start; the downloader's tasks are not this group's subject.
      Future<void> start() async {
        await restart();
        (manager() as MobileModelManager).debugCleanupTasksOfType =
            (_, _) async {};
      }

      /// A 2.8 record of [name] from [url] with core's copy.
      Future<File> plant(String name, String url, repo.ModelType type) async {
        await SharedPreferencesModelRepository().saveModel(
          repo.ModelInfo(
            id: name,
            source: ModelSource.network(url),
            installedAt: DateTime.utc(2100),
            sizeBytes: _bytes.length,
            type: type,
            hasLoraWeights: false,
          ),
        );
        return File(
            await ServiceRegistry.instance.fileSystemService.getReadTargetPath(
              name,
            ),
          )
          ..createSync(recursive: true)
          ..writeAsBytesSync(_bytes);
      }

      test('an install removes the type\'s other models once in place; '
          'calling it again for the installed model changes nothing', () async {
        await start();
        await manager().ensureModelReadyFromSpec(specO);

        await manager().ensureModelReadyFromSpec(replacing);
        expect(await manager().isModelInstalled(specO), isFalse);

        // Installed again, not made active: the replacing model stays the
        // active one, and calling ensure for it again changes nothing.
        await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
        ).fromNetwork('https://a.example/o.task').install(activate: false);
        await manager().ensureModelReadyFromSpec(replacing);
        expect(await manager().isModelInstalled(specO), isTrue);
        expect(await manager().isModelInstalled(replacing), isTrue);
      });

      test('after a restart, calling it again for the active model changes '
          'nothing (the active spec is rebuilt from its files)', () async {
        await start();
        await manager().ensureModelReadyFromSpec(replacing);
        await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
        ).fromNetwork('https://a.example/o.task').install(activate: false);

        await start();
        await manager().ensureModelReadyFromSpec(replacing);

        expect(await manager().isModelInstalled(specO), isTrue);
      });

      test(
        'the active model restored from its installation without an id '
        '(C2) is the active one: calling ensure for it changes nothing',
        () async {
          await installedBy28(_roles.first);
          await FlutterEdgeAi.installModel(
            modelType: ModelType.gemmaIt,
          ).fromNetwork('https://a.example/m.task').install(activate: false);
          await FlutterEdgeAi.installModel(
            modelType: ModelType.gemmaIt,
          ).fromNetwork('https://a.example/o.task').install(activate: false);

          await start();
          await manager().ensureModelReadyFromSpec(replacing);

          expect(await manager().isModelInstalled(specO), isTrue);
        },
      );

      test('a model installed earlier but not active (its activation failed '
          'after the publish) removes the others when made active', () async {
        await start();
        await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
        ).fromNetwork('https://a.example/m.task').install(activate: false);
        await manager().ensureModelReadyFromSpec(specO);
        final downloads = _Downloads.count;

        await manager().ensureModelReadyFromSpec(replacing);

        expect(_Downloads.count, downloads, reason: 'nothing transferred');
        expect(await manager().isModelInstalled(specO), isFalse);
      });

      test('a failed install removes nothing', () async {
        await start();
        await manager().ensureModelReadyFromSpec(specO);
        _Downloads.failing.add('https://a.example/m.task');

        await expectLater(
          manager().ensureModelReadyFromSpec(replacing),
          throwsA(isA<ModelStorageException>()),
        );

        expect(await manager().isModelInstalled(specO), isTrue);
      });

      test('another model\'s 2.8 record of this type beside a name it clears '
          'goes with its copy', () async {
        await start();
        await manager().ensureModelReadyFromSpec(specO);
        final copy = await plant(
          'o.task',
          'https://b.example/o.task',
          repo.ModelType.inference,
        );

        await manager().ensureModelReadyFromSpec(replacing);

        expect(
          await SharedPreferencesModelRepository().loadModel('o.task'),
          isNull,
        );
        expect(copy.existsSync(), isFalse);
      });

      test('uninstallModel of a name an installation holds, with another '
          'model\'s 2.8 record kept behind it: the first call removes the '
          'installation\'s file, and that model answers for the name; the '
          'second removes it', () async {
        await start();
        await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
        ).fromNetwork('https://a.example/o.task').install(activate: false);
        final v2File = File(await FlutterEdgeAi.getModelPath('o.task'));
        final copy = await plant(
          'o.task',
          'https://b.example/o.task',
          repo.ModelType.inference,
        );
        final legacy = SharedPreferencesModelRepository();

        await FlutterEdgeAi.uninstallModel('o.task');
        expect(v2File.existsSync(), isFalse);
        expect(await legacy.loadModel('o.task'), isNotNull);
        expect(copy.existsSync(), isTrue);
        expect(await FlutterEdgeAi.getModelPath('o.task'), copy.path);

        await FlutterEdgeAi.uninstallModel('o.task');
        expect(await legacy.loadModel('o.task'), isNull);
        expect(copy.existsSync(), isFalse);
      });

      test('another role\'s 2.8 record beside a name it clears stays, with '
          'its copy, and answers for the name', () async {
        await start();
        await manager().ensureModelReadyFromSpec(specO);
        final copy = await plant(
          'o.task',
          'https://b.example/o.task',
          repo.ModelType.embedding,
        );

        await manager().ensureModelReadyFromSpec(replacing);

        final record = await ServiceRegistry.instance.modelRepository.loadModel(
          'o.task',
        );
        expect(record?.v2Path, isNull);
        expect(record?.type, repo.ModelType.embedding);
        expect(copy.existsSync(), isTrue);
      });
    });

    test('an error after a cancel, other than the cancel\'s own, is said in '
        'release builds', () async {
      await restart();
      _Downloads.stalled.add('https://a.example/m.task');
      _Downloads.failAfterCancel = true;
      final warnings = <String>[];
      final started = Completer<void>();

      await runZoned(
        () async {
          final subscription = FlutterEdgeAiPlugin.instance.modelManager
              .downloadModelWithProgress(specA)
              .listen((_) {
                if (!started.isCompleted) started.complete();
              });
          await started.future;
          await subscription.cancel();
        },
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) {
            if (line.startsWith('[flutter_edge_ai] WARNING:')) {
              warnings.add(line);
            }
            parent.print(zone, line);
          },
        ),
      );

      expect(warnings, isNotEmpty);
    });

    test(
      'ensureModelReadyFromSpec of a fromFile spec stays on the 2.8 path',
      () async {
        await restart();
        final dir = await Directory.systemTemp.createTemp('fea_user_');
        addTearDown(() => dir.delete(recursive: true));
        final own = File(p.join(dir.path, 'm.task'))..writeAsBytesSync(_bytes);

        await FlutterEdgeAiPlugin.instance.modelManager
            .ensureModelReadyFromSpec(
              InferenceModelSpec(
                name: 'm',
                modelSource: ModelSource.file(own.path),
                modelType: ModelType.gemmaIt,
              ),
            );

        expect(await FlutterEdgeAi.getModelPath('m.task'), own.path);
      },
    );
  });

  test('at start, a 2.8 record of a name install storage v2 holds goes, '
      'with core\'s copy (a death between publish and forget, or a '
      'downgrade)', () async {
    await restart();
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('https://a.example/m.task').install();
    final legacy = SharedPreferencesModelRepository();
    // Core's 2.8 directory, not the v2 file the name resolves to now.
    final copy =
        File(
            await ServiceRegistry.instance.fileSystemService.getReadTargetPath(
              'm.task',
            ),
          )
          ..createSync(recursive: true)
          ..writeAsBytesSync(_bytes);
    await legacy.saveModel(
      repo.ModelInfo(
        id: 'm.task',
        source: ModelSource.network('https://a.example/m.task'),
        installedAt: DateTime.utc(2026, 12),
        sizeBytes: _bytes.length,
        type: repo.ModelType.inference,
        hasLoraWeights: false,
      ),
    );

    await restart();

    expect(await legacy.loadModel('m.task'), isNull);
    expect(copy.existsSync(), isFalse);
    expect(
      p.isWithin(
        await testV2Root(),
        await FlutterEdgeAi.getModelPath('m.task'),
      ),
      isTrue,
    );
  });

  test(
    'at start, the 2.8 record of a name whose v2 file is not there (an '
    'optional file a death kept from moving in) stays, with its copy',
    () async {
      await restart();
      await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
          .fromNetwork('https://a.example/m.task')
          .withLoraFromNetwork('https://a.example/l.bin')
          .install();
      const lora = 'm__l.bin';
      File(await FlutterEdgeAi.getModelPath(lora)).deleteSync();
      final legacy = SharedPreferencesModelRepository();
      await legacy.saveModel(
        repo.ModelInfo(
          id: lora,
          source: ModelSource.network('https://a.example/l.bin'),
          installedAt: DateTime.utc(2026, 12),
          sizeBytes: _bytes.length,
          type: repo.ModelType.inference,
          hasLoraWeights: false,
        ),
      );
      final copy =
          File(
              await ServiceRegistry.instance.fileSystemService
                  .getReadTargetPath(lora),
            )
            ..createSync(recursive: true)
            ..writeAsBytesSync(_bytes);

      await restart();

      expect(await legacy.loadModel(lora), isNotNull);
      expect(copy.existsSync(), isTrue);
      keptLegacyBeside.add(lora);
    },
  );

  test('on Windows a copy is known but not movable (core\'s 2.8 directory '
      'is every app\'s)', () async {
    await restart();
    await SharedPreferencesModelRepository().saveModel(
      repo.ModelInfo(
        id: 'm.task',
        source: ModelSource.network('https://a.example/m.task'),
        installedAt: DateTime.utc(2026, 12),
        sizeBytes: _bytes.length,
        type: repo.ModelType.inference,
        hasLoraWeights: false,
      ),
    );
    File(await ModelFileSystemManager.getModelFilePath('m.task'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(_bytes);
    final legacy = SharedPreferencesModelRepository();

    expect(
      (await legacyCopyOf(legacy, 'm.task', windows: false))!.movable,
      isTrue,
    );
    expect(
      (await legacyCopyOf(legacy, 'm.task', windows: true))!.movable,
      isFalse,
    );
  });
}

/// Removes the installation id from [label]'s active identity, as 2.8
/// wrote it.
Future<void> _dropInstallationId(String label) async {
  final prefs = await SharedPreferences.getInstance();
  if (label == 'embedding') {
    final key = PreferencesKeys.activeEmbeddingIdentityRecord;
    final record = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
    expect(record.remove('installationId'), isNotNull, reason: 'the premise');
    await prefs.setString(key, jsonEncode(record));
    return;
  }
  final key = switch (label) {
    'inference' => PreferencesKeys.activeInferenceIdentity,
    'stt' => PreferencesKeys.activeSttIdentity,
    _ => PreferencesKeys.activeTtsIdentity,
  };
  final identity = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
  expect(
    identity.remove(PreferencesKeys.activeInstallationId),
    isNotNull,
    reason: 'the premise',
  );
  await prefs.setString(key, jsonEncode(identity));
}

final class _Downloads implements DownloadService {
  static int count = 0;

  /// URLs whose download fails.
  static final failing = <String>{};

  /// The token of each download, by URL.
  static final tokens = <String, String?>{};

  /// URLs whose download waits, after its first progress, for its cancel.
  static final stalled = <String>{};

  /// URLs whose download was cancelled.
  static final cancelled = <String>{};

  /// Whether a stalled download fails with another error once cancelled.
  static var failAfterCancel = false;

  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    count++;
    await File(targetPath).writeAsBytes(_bytes);
  }

  @override
  Stream<int> downloadWithProgress(
    String url,
    String targetPath, {
    String? token,
    int maxRetries = 10,
    CancelToken? cancelToken,
    bool? foreground,
  }) async* {
    count++;
    tokens[url] = token;
    if (failing.contains(url)) throw const HttpException('refused');
    if (stalled.contains(url)) {
      await File(targetPath).writeAsBytes(_bytes.sublist(0, 1));
      yield 10;
      await cancelToken!.whenCancelled;
      // A download takes a while to stop.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      cancelled.add(url);
      if (failAfterCancel) throw const HttpException('broken');
      cancelToken.throwIfCancelled();
    }
    await File(targetPath).writeAsBytes(_bytes);
    yield 100;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
