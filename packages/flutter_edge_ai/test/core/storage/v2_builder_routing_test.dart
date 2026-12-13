// Install storage v2 through the builders: a native network or asset
// install of every role lands in its installation's directory under the v2
// root, and a name is either 2.8 or install storage v2: a download takes
// its names from 2.8 once in place; a fromFile first uninstalls the
// installation of its slot, is refused a name another model holds, and is
// that installation when it names the paths core gave. Storage stats count
// the v2 files.
//
// Run: flutter test test/core/storage/v2_builder_routing_test.dart

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/platform/mobile_service_factory.dart'
    show forgetLegacyName;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/utils/local_file_io.dart'
    show debugBundledResourcesAreCopies;
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;

import '../../support/temp_path_provider.dart';
import '../../support/v2_invariants.dart';
import '../../support/v2_test_root.dart';

/// Over the 1 MiB core requires of a model file.
final _bytes = Uint8List(1024 * 1024 + 16);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FlutterEdgeAiPlugin previous;

  setUp(() async {
    await useTempPathProvider();
    // The strict checker, before the temporary paths go.
    addTearDown(expectStorageInvariants);
    SharedPreferences.setMockInitialValues({});
    previous = FlutterEdgeAiPlugin.instance;
    FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(downloadService: _Downloads());
    await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
  });

  tearDown(() {
    _Downloads.sizes.clear();
    FlutterEdgeAiPlugin.instance = previous;
    ServiceRegistry.reset();
  });

  Future<void> expectUnderV2Root(List<String> names) async {
    for (final name in names) {
      final at = await FlutterEdgeAi.getModelPath(name);
      expect(p.isWithin(await testV2Root(), at), isTrue, reason: name);
      expect(File(at).existsSync(), isTrue, reason: name);
    }
  }

  test('an inference model', () async {
    await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
        .fromNetwork('https://a.example/m.task')
        .install();
    await expectUnderV2Root(['m.task']);
  });

  test('an embedder', () async {
    final install = await FlutterEdgeAi.installEmbedder()
        .modelFromNetwork('https://a.example/e.tflite')
        .tokenizerFromNetwork('https://a.example/e.json')
        .install();
    await expectUnderV2Root([for (final f in install.spec.files) f.filename]);
  });

  test('a speech-to-text model', () async {
    final install = await FlutterEdgeAi.installStt()
        .modelFromNetwork('https://a.example/s.tflite')
        .tokenizerFromNetwork('https://a.example/s.json')
        .ofType(SttModelType.moonshine)
        .install();
    await expectUnderV2Root([for (final f in install.spec.files) f.filename]);
  });

  test('a 2.8 install of the name takes it, and the v2 file goes', () async {
    await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
        .fromNetwork('https://a.example/m.task')
        .install();
    final v2File = File(await FlutterEdgeAi.getModelPath('m.task'));

    final picked = await Directory.systemTemp.createTemp('fea_picked_');
    addTearDown(() => picked.delete(recursive: true));
    final own = File(p.join(picked.path, 'm.task'))..writeAsBytesSync(_bytes);
    await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
        .fromFile(own.path)
        .install();

    expect(await FlutterEdgeAi.getModelPath('m.task'), own.path);
    expect(v2File.existsSync(), isFalse);
    expect(own.existsSync(), isTrue);
  });

  test('an install the 2.8 path takes again (its main file has a 2.8 record '
      'now) does not lose a file it still had in its install storage v2 '
      'installation', () async {
    Future<InferenceInstallation> installX() =>
        FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
            .fromNetwork('https://a.example/m.task')
            .withLoraFromNetwork('https://a.example/l.bin')
            .install();
    final x = await installX();
    final lora = x.spec.files[1].filename;
    final picked = await Directory.systemTemp.createTemp('fea_picked_');
    addTearDown(() => picked.delete(recursive: true));
    final own = File(p.join(picked.path, 'm.task'))..writeAsBytesSync(_bytes);
    await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
        .fromFile(own.path)
        .install();

    await installX();

    final repository = ServiceRegistry.instance.modelRepository;
    expect(await repository.isInstalled(lora), isTrue);
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final paths = await manager.getModelFilePaths(
      manager.activeInferenceModel!,
    );
    expect(paths, isNotNull);
    for (final path in paths!.values) {
      expect(File(path).existsSync(), isTrue, reason: path);
    }
  });

  test('fromFile of the path core gave for an install storage v2 model is '
      'that model: its files stay', () async {
    await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
        .fromNetwork('https://a.example/m.task')
        .install();
    final at = await FlutterEdgeAi.getModelPath('m.task');

    await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
        .fromFile(at)
        .install();

    expect(File(at).existsSync(), isTrue);
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final paths = await manager.getModelFilePaths(
      manager.activeInferenceModel!,
    );
    for (final path in paths!.values) {
      expect(File(path).existsSync(), isTrue, reason: path);
    }
  });

  test('a 2.8-path install checks the copy it wrote, not the install storage '
      'v2 copy of the name it takes', () async {
    Future<EmbeddingInstallation> installX({int? tokenizerSize}) =>
        FlutterEdgeAi.installEmbedder()
            .modelFromNetwork('https://a.example/e.tflite')
            .tokenizerFromNetwork(
              'https://a.example/t.json',
              filename: 'tok.json',
              expectedSize: tokenizerSize,
            )
            .install();
    await installX();
    // The model's name taken by a 2.8 install: X keeps its tokenizer in v2.
    final picked = await Directory.systemTemp.createTemp('fea_picked_');
    addTearDown(() => picked.delete(recursive: true));
    final own = File(p.join(picked.path, 'e.tflite'))..writeAsBytesSync(_bytes);
    await FlutterEdgeAi.installEmbedder()
        .modelFromFile(own.path)
        .tokenizerFromNetwork('https://b.example/t.json', filename: 'tok2.json')
        .install();
    _Downloads.sizes['https://a.example/t.json'] = 3;

    await expectLater(
      installX(tokenizerSize: _bytes.length),
      throwsA(isA<ModelValidationException>()),
    );
  });

  test('an install of the name from another source replaces it once '
      'active; a failed one keeps it', () async {
    Future<InferenceInstallation> install(String url) =>
        FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
            .fromNetwork(url)
            .install();
    await install('https://a.example/m.task');
    final first = File(await FlutterEdgeAi.getModelPath('m.task'));

    _Downloads.failing = true;
    await expectLater(install('https://b.example/m.task'), throwsA(anything));
    _Downloads.failing = false;
    expect(first.existsSync(), isTrue, reason: 'a failed update keeps it');
    expect(await FlutterEdgeAi.getModelPath('m.task'), first.path);

    await install('https://b.example/m.task');
    final second = File(await FlutterEdgeAi.getModelPath('m.task'));
    expect(second.path, isNot(first.path));
    expect(second.existsSync(), isTrue);
    expect(first.parent.existsSync(), isFalse, reason: 'replaced');
    expect(
      [for (final m in await FlutterEdgeAi.listInstalledModels()) m],
      ['m.task'],
    );
  });

  test('a cancel that lands once the files are published does not stop '
      'the install: it is active, and the one it replaced is gone', () async {
    await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
        .fromNetwork('https://a.example/m.task')
        .install();
    final first = File(await FlutterEdgeAi.getModelPath('m.task'));

    final token = CancelToken();
    final gate = Completer<void>();
    // Holds the lane once the download is done: the publish waits for it.
    _Downloads.afterWrite = () => unawaited(
      ServiceRegistry.instance.lifecycleLane.run(() => gate.future),
    );
    final install = FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
        .fromNetwork('https://b.example/m.task')
        .withCancelToken(token)
        .install();
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    _Downloads.afterWrite = null;
    token.cancel();
    gate.complete();

    await install;
    expect(
      (FlutterEdgeAi.activeModelSpec!.files.single.source as NetworkSource).url,
      'https://b.example/m.task',
    );
    expect(first.parent.existsSync(), isFalse);
  });

  group('a name is either 2.8 or install storage v2, per role', () {
    late Directory user;
    setUp(() async {
      user = await Directory.systemTemp.createTemp('fea_user_');
    });
    tearDown(() => user.delete(recursive: true));

    Future<void> write(Iterable<String> relative) async {
      for (final r in relative) {
        final file = File(p.join(user.path, r));
        await file.parent.create(recursive: true);
        await file.writeAsBytes(_bytes);
      }
    }

    String tts(String fn) => switch (TtsModelType.matcha.fetchLocationFor(fn)) {
      TtsRelativeSuffix(:final suffix) => suffix,
      TtsAbsoluteUrl() => fn,
    };

    final roles = <_Role>[
      _Role(
        'inference',
        network: (h) async => (await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
        ).fromNetwork('https://$h/m.task').install()).spec,
        fromFile: (d) async {
          await write(['m.task']);
          return (await FlutterEdgeAi.installModel(
            modelType: ModelType.gemmaIt,
          ).fromFile(p.join(d, 'm.task')).install()).spec;
        },
        // An embedder of the model's name (LoRA names are the model's own).
        other: () async =>
            (await FlutterEdgeAi.installEmbedder()
                    .modelFromNetwork('https://o.example/m.task')
                    .tokenizerFromNetwork('https://o.example/et.json')
                    .install())
                .spec,
        clashing: (d) async {
          await write(['m.task']);
          await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
              .fromFile(p.join(d, 'm.task'))
              .install();
        },
      ),
      _Role(
        'embedding',
        network: (h) async =>
            (await FlutterEdgeAi.installEmbedder()
                    .modelFromNetwork('https://$h/e.tflite')
                    .tokenizerFromNetwork(
                      'https://$h/e.json',
                      filename: 'e.json',
                    )
                    .install())
                .spec,
        fromFile: (d) async {
          await write(['e.tflite', 'e.json']);
          return (await FlutterEdgeAi.installEmbedder()
                  .modelFromFile(p.join(d, 'e.tflite'))
                  .tokenizerFromFile(p.join(d, 'e.json'), filename: 'e.json')
                  .install())
              .spec;
        },
        // A speech-to-text model of the embedder's model name.
        other: () async =>
            (await FlutterEdgeAi.installStt()
                    .modelFromNetwork('https://o.example/e.tflite')
                    .tokenizerFromNetwork('https://o.example/st.json')
                    .ofType(SttModelType.moonshine)
                    .install())
                .spec,
        clashing: (d) async {
          await write(['e.tflite', 'e.json']);
          await FlutterEdgeAi.installEmbedder()
              .modelFromFile(p.join(d, 'e.tflite'))
              .tokenizerFromFile(p.join(d, 'e.json'), filename: 'e.json')
              .install();
        },
      ),
      _Role(
        'stt',
        network: (h) async =>
            (await FlutterEdgeAi.installStt()
                    .modelFromNetwork('https://$h/s.tflite')
                    .tokenizerFromNetwork('https://$h/s.json')
                    .ofType(SttModelType.moonshine)
                    .install())
                .spec,
        fromFile: (d) async {
          await write(['s.tflite', 's.json']);
          return (await FlutterEdgeAi.installStt()
                  .modelFromFile(p.join(d, 's.tflite'))
                  .tokenizerFromFile(p.join(d, 's.json'))
                  .ofType(SttModelType.moonshine)
                  .install())
              .spec;
        },
        // An embedder of the speech model's name.
        other: () async =>
            (await FlutterEdgeAi.installEmbedder()
                    .modelFromNetwork('https://o.example/s.tflite')
                    .tokenizerFromNetwork('https://o.example/et.json')
                    .install())
                .spec,
        clashing: (d) async {
          await write(['s.tflite', 's.json']);
          await FlutterEdgeAi.installStt()
              .modelFromFile(p.join(d, 's.tflite'))
              .tokenizerFromFile(p.join(d, 's.json'))
              .ofType(SttModelType.moonshine)
              .install();
        },
      ),
      _Role(
        'tts',
        network: (h) async =>
            (await FlutterEdgeAi.installTts()
                    .fromNetwork('https://$h/matcha/')
                    .ofType(TtsModelType.matcha)
                    .install())
                .spec,
        fromFile: (d) async {
          await write([for (final fn in TtsModelType.matcha.manifest) tts(fn)]);
          return (await FlutterEdgeAi.installTts()
                  .fromFile(d)
                  .ofType(TtsModelType.matcha)
                  .install())
              .spec;
        },
        // None: a voice's files are named after the voice.
        other: null,
        clashing: (_) async {},
      ),
    ];

    test('a download over a 2.8 copy of its name deletes core\'s copy and '
        'its record', () async {
      final legacy = SharedPreferencesModelRepository();
      final copy = File(await ModelFileSystemManager.getModelFilePath('m.task'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(_bytes);
      await legacy.saveModel(
        repo.ModelInfo(
          id: 'm.task',
          source: ModelSource.network('https://old.example/m.task'),
          installedAt: DateTime.utc(2026, 12),
          sizeBytes: _bytes.length,
          type: repo.ModelType.inference,
          hasLoraWeights: false,
        ),
      );

      await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
          .fromNetwork('https://a.example/m.task')
          .install();

      expect(copy.existsSync(), isFalse);
      expect(await legacy.loadModel('m.task'), isNull);
      expect(
        p.isWithin(
          await testV2Root(),
          await FlutterEdgeAi.getModelPath('m.task'),
        ),
        isTrue,
      );
    });

    test('a refused fromFile (install(activate: false) over the active '
        'model\'s name) leaves its install storage v2 installation', () async {
      await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
          .fromNetwork('https://a.example/m.task')
          .install();
      final at = await FlutterEdgeAi.getModelPath('m.task');
      await write(['m.task']);

      await expectLater(
        FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
            .fromFile(p.join(user.path, 'm.task'))
            .install(activate: false),
        throwsA(isA<StateError>()),
      );
      expect(File(at).existsSync(), isTrue);
      expect(await FlutterEdgeAi.getModelPath('m.task'), at);
    });

    test(
      'an uninstall takes a 2.8 record of its own names left beside its '
      'installation (a process death before the install forgot it)',
      () async {
        final install = await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
        ).fromNetwork('https://a.example/m.task').install();
        final legacy = SharedPreferencesModelRepository();
        final copy =
            File(await ModelFileSystemManager.getModelFilePath('m.task'))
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

        await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(
          install.spec,
        );

        expect(await legacy.loadModel('m.task'), isNull);
        expect(copy.existsSync(), isFalse);
        expect(
          await ServiceRegistry.instance.modelRepository.isInstalled('m.task'),
          isFalse,
        );
      },
    );

    group('forgetLegacyName', () {
      Future<File> legacyCopy(String name, ModelSource source) async {
        await SharedPreferencesModelRepository().saveModel(
          repo.ModelInfo(
            id: name,
            source: source,
            installedAt: DateTime.utc(2026, 12),
            sizeBytes: _bytes.length,
            type: repo.ModelType.inference,
            hasLoraWeights: false,
          ),
        );
        return File(await ModelFileSystemManager.getModelFilePath('m.task'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(_bytes);
      }

      test('deletes core\'s copy and the record', () async {
        final copy = await legacyCopy(
          'm.task',
          ModelSource.network('https://old.example/m.task'),
        );
        final legacy = SharedPreferencesModelRepository();

        await forgetLegacyName(legacy, 'm.task', windows: false);

        expect(copy.existsSync(), isFalse);
        expect(await legacy.loadModel('m.task'), isNull);
      });

      test('on Windows keeps the copy (core\'s 2.8 directory is every '
          'app\'s) and drops the record', () async {
        final copy = await legacyCopy(
          'm.task',
          ModelSource.network('https://old.example/m.task'),
        );
        final legacy = SharedPreferencesModelRepository();

        await forgetLegacyName(legacy, 'm.task', windows: true);

        expect(copy.existsSync(), isTrue);
        expect(await legacy.loadModel('m.task'), isNull);
      });

      test('keeps a copy another 2.8 record shares (an Android bundled '
          'resource named as a download)', () async {
        debugBundledResourcesAreCopies = true;
        addTearDown(() => debugBundledResourcesAreCopies = null);
        final copy = await legacyCopy(
          'm.task',
          ModelSource.network('https://old.example/m.task'),
        );
        await legacyCopy('other', ModelSource.bundled('m.task'));
        final legacy = SharedPreferencesModelRepository();

        await forgetLegacyName(legacy, 'm.task', windows: false);

        expect(copy.existsSync(), isTrue);
        expect(await legacy.loadModel('m.task'), isNull);
        expect(await legacy.loadModel('other'), isNotNull);
      });
    });

    for (final role in roles) {
      group(role.label, () {
        test('a download over a 2.8 install of its names goes to install '
            'storage v2, and the 2.8 records of the names go; the app\'s '
            'files stay', () async {
          final local = await role.fromFile(user.path);
          final spec = await role.network('a.example');
          final legacy = SharedPreferencesModelRepository();
          final protected = ServiceRegistry.instance.protectedFilesRegistry;
          for (final f in spec.files) {
            final record = await ServiceRegistry.instance.modelRepository
                .loadModel(f.filename);
            expect(record?.v2Path, isNotNull, reason: f.filename);
            expect(
              await legacy.loadModel(f.filename),
              isNull,
              reason: '${f.filename}: one name, one place',
            );
            expect(await protected.getExternalPath(f.filename), isNull);
          }
          for (final f in local.files) {
            expect(
              File((f.source as FileSource).path).existsSync(),
              isTrue,
              reason: 'the app\'s own file',
            );
          }
        });

        test('a fromFile over its install storage v2 installation '
            'uninstalls that installation whole first', () async {
          final spec = await role.network('a.example');
          final v2Dir = File(
            await FlutterEdgeAi.getModelPath(spec.files.first.filename),
          ).parent;
          expect(v2Dir.existsSync(), isTrue);

          final local = await role.fromFile(user.path);

          expect(v2Dir.existsSync(), isFalse);
          for (final f in local.files) {
            expect(
              await FlutterEdgeAi.getModelPath(f.filename),
              (f.source as FileSource).path,
              reason: f.filename,
            );
          }
        });

        test(
          'a fromFile of a name another model holds in install storage '
          'v2 is refused by name, and nothing changes',
          skip: role.other == null
              ? 'a voice\'s files are named after it: no other model holds one'
              : false,
          () async {
            final other = await role.other!();
            final before = {
              for (final f in other.files)
                f.filename: await FlutterEdgeAi.getModelPath(f.filename),
            };

            await expectLater(
              role.clashing(user.path),
              throwsA(
                isA<StateError>().having(
                  (e) => e.message,
                  'message',
                  endsWith('belongs to ${other.name}; uninstall it first.'),
                ),
              ),
            );
            for (final MapEntry(key: name, value: at) in before.entries) {
              expect(await FlutterEdgeAi.getModelPath(name), at, reason: name);
              expect(File(at).existsSync(), isTrue, reason: name);
            }
          },
        );

        test(
          'a fromFile of the paths core gave for its install storage v2 '
          'installation is that installation: nothing written',
          skip: role.label == 'tts'
              ? 'a voice\'s fromFile reads its repository layout, not the '
                    'file names core stores it under'
              : false,
          () async {
            final spec = await role.network('a.example');
            final at = {
              for (final f in spec.files)
                f.filename: await FlutterEdgeAi.getModelPath(f.filename),
            };
            final dir = File(at.values.first).parent.path;
            final legacy = SharedPreferencesModelRepository();

            await role.fromV2(spec, dir);

            for (final MapEntry(key: name, value: path) in at.entries) {
              expect(File(path).existsSync(), isTrue, reason: name);
              expect(await FlutterEdgeAi.getModelPath(name), path);
              expect(await legacy.loadModel(name), isNull, reason: name);
            }
          },
        );
      });
    }
  });

  test('storage stats count the files under the v2 root', () async {
    final before = await FlutterEdgeAi.getStorageInfo();
    await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
        .fromNetwork('https://a.example/m.task')
        .install();
    final after = await FlutterEdgeAi.getStorageInfo();
    expect(after.totalFiles, before.totalFiles + 1);
    expect(after.totalSizeBytes, before.totalSizeBytes + _bytes.length);
  });
}

/// One role's installs for the seam tests: from the network (host given),
/// from the app's files in a directory, another model holding one of its
/// names, and the fromFile that would take that name.
final class _Role {
  _Role(
    this.label, {
    required this.network,
    required this.fromFile,
    required this.other,
    required this.clashing,
  });

  final String label;
  final Future<ModelSpec> Function(String host) network;
  final Future<ModelSpec> Function(String directory) fromFile;
  final Future<ModelSpec> Function()? other;
  final Future<void> Function(String directory) clashing;

  /// A fromFile of [spec]'s files where core put them (under [directory]).
  Future<void> fromV2(ModelSpec spec, String directory) async {
    String at(int i) => p.join(directory, spec.files[i].filename);
    switch (spec) {
      case InferenceModelSpec():
        await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
            .fromFile(at(0))
            .install();
      case EmbeddingModelSpec():
        await FlutterEdgeAi.installEmbedder()
            .modelFromFile(at(0))
            .tokenizerFromFile(at(1), filename: spec.files[1].filename)
            .install();
      case SttModelSpec():
        await FlutterEdgeAi.installStt()
            .modelFromFile(at(0))
            .tokenizerFromFile(at(1))
            .ofType(SttModelType.moonshine)
            .install();
      case TtsModelSpec():
        throw UnsupportedError('see the test\'s skip');
    }
  }
}

final class _Downloads implements DownloadService {
  static bool failing = false;
  static void Function()? afterWrite;

  /// The size a download of a URL writes, when not [_bytes]'.
  static final sizes = <String, int>{};

  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) => File(targetPath)
      .writeAsBytes(sizes.containsKey(url) ? Uint8List(sizes[url]!) : _bytes);

  @override
  Stream<int> downloadWithProgress(
    String url,
    String targetPath, {
    String? token,
    int maxRetries = 10,
    CancelToken? cancelToken,
    bool? foreground,
  }) async* {
    if (failing) throw const HttpException('refused');
    await File(targetPath)
        .writeAsBytes(sizes.containsKey(url) ? Uint8List(sizes[url]!) : _bytes);
    afterWrite?.call();
    yield 100;
  }
}
