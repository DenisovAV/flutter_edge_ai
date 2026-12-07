// Install storage v2 through the builders: a native network or asset
// install of every role lands in its installation's directory under the v2
// root; a 2.8 install (fromFile) of a name a v2 installation listed takes
// the name, and the v2 file goes; storage stats count the v2 files.
//
// Run: flutter test test/core/storage/v2_builder_routing_test.dart

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';

import '../../support/temp_path_provider.dart';
import '../../support/v2_test_root.dart';

/// Over the 1 MiB core requires of a model file.
final _bytes = Uint8List(1024 * 1024 + 16);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FlutterEdgeAiPlugin previous;

  setUp(() async {
    await useTempPathProvider();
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
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('https://a.example/m.task').install();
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
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('https://a.example/m.task').install();
    final v2File = File(await FlutterEdgeAi.getModelPath('m.task'));

    final picked = await Directory.systemTemp.createTemp('fea_picked_');
    addTearDown(() => picked.delete(recursive: true));
    final own = File(p.join(picked.path, 'm.task'))..writeAsBytesSync(_bytes);
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromFile(own.path).install();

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
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromFile(own.path).install();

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
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('https://a.example/m.task').install();
    final at = await FlutterEdgeAi.getModelPath('m.task');

    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromFile(at).install();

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
        FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
        ).fromNetwork(url).install();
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
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('https://a.example/m.task').install();
    final first = File(await FlutterEdgeAi.getModelPath('m.task'));

    final token = CancelToken();
    final gate = Completer<void>();
    // Holds the lane once the download is done: the publish waits for it.
    _Downloads.afterWrite = () => unawaited(
      ServiceRegistry.instance.lifecycleLane.run(() => gate.future),
    );
    final install = FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('https://b.example/m.task').withCancelToken(token).install();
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

  test('storage stats count the files under the v2 root', () async {
    final before = await FlutterEdgeAi.getStorageInfo();
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('https://a.example/m.task').install();
    final after = await FlutterEdgeAi.getStorageInfo();
    expect(after.totalFiles, before.totalFiles + 1);
    expect(after.totalSizeBytes, before.totalSizeBytes + _bytes.length);
  });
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
  }) => File(
    targetPath,
  ).writeAsBytes(sizes.containsKey(url) ? Uint8List(sizes[url]!) : _bytes);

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
    await File(
      targetPath,
    ).writeAsBytes(sizes.containsKey(url) ? Uint8List(sizes[url]!) : _bytes);
    afterWrite?.call();
    yield 100;
  }
}
