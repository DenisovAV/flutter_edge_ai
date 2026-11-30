// The example's delete paths against core, which refuses uninstallModel on a
// file the active embedder, STT or TTS model reads: a file of an active model
// goes through that role's uninstall (the active embedder's tokenizer goes
// with it, and the delete dialog says so), and a failed delete reaches the
// screen.
//
// Files are installed with fromFile from a temporary directory, so nothing
// downloads; the backends are fakes, the rest is core.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_example/models/embedding_model.dart' as example;
import 'package:flutter_edge_ai_example/services/downloaded_model_deleter.dart';
import 'package:flutter_edge_ai_example/services/embedding_download_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Over core's size floors (1 MB for model files).
final _bytes = Uint8List(1024 * 1024 + 16);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory source;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('example_deleter_');
    source = Directory('${root.path}/src')..createSync();
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues({});
    await FlutterEdgeAi.initialize(
      embeddingBackends: [_Embedding()],
      sttBackends: [_Stt()],
      ttsBackends: [_Tts()],
    );
  });

  tearDown(() async {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  String file(String name) {
    final f = File('${source.path}/$name')..writeAsBytesSync(_bytes);
    return f.path;
  }

  Future<void> installEmbedder(String model, String tokenizer) =>
      FlutterEdgeAi.installEmbedder()
          .modelFromFile(file(model), filename: model)
          .tokenizerFromFile(file(tokenizer), filename: tokenizer)
          .install();

  group('DownloadedModelDeleter', () {
    for (final row in ['emb.tflite', 'tok.json']) {
      test(
        'deleting the active embedder\'s $row uninstalls the embedder',
        () async {
          await installEmbedder('emb.tflite', 'tok.json');
          expect(FlutterEdgeAi.activeEmbedderSpec, isNotNull);

          await DownloadedModelDeleter.delete(row);

          expect(FlutterEdgeAi.activeEmbedderSpec, isNull);
          expect(await FlutterEdgeAi.isModelInstalled('emb.tflite'), isFalse);
          expect(await FlutterEdgeAi.isModelInstalled('tok.json'), isFalse);
        },
      );
    }

    test('deleting the active STT model\'s file uninstalls it', () async {
      await FlutterEdgeAi.installStt()
          .modelFromFile(file('stt.tflite'))
          .tokenizerFromFile(file('stt.json'))
          .ofType(SttModelType.moonshine)
          .install();
      expect(FlutterEdgeAi.activeSttSpec, isNotNull);

      await DownloadedModelDeleter.delete('stt.tflite');

      expect(FlutterEdgeAi.activeSttSpec, isNull);
      expect(await FlutterEdgeAi.isModelInstalled('stt.tflite'), isFalse);
    });

    test('deleting the active TTS model\'s file uninstalls it', () async {
      final bundle = Directory('${source.path}/matcha')..createSync();
      for (final name in TtsModelType.matcha.manifest) {
        File('${bundle.path}/$name').writeAsBytesSync(_bytes);
      }
      await FlutterEdgeAi.installTts()
          .fromFile(bundle.path)
          .ofType(TtsModelType.matcha)
          .install();
      final spec = FlutterEdgeAi.activeTtsSpec!;
      final row = spec.files.first.filename;

      await DownloadedModelDeleter.delete(row);

      expect(FlutterEdgeAi.activeTtsSpec, isNull);
      expect(await FlutterEdgeAi.isModelInstalled(row), isFalse);
    });
  });

  group('EmbeddingModelDownloadService.deleteModel', () {
    const model = example.EmbeddingModel.embeddingGemma256;

    test('the active model goes through uninstallEmbedder', () async {
      await installEmbedder(model.filename, model.tokenizerFilename!);
      expect(FlutterEdgeAi.activeEmbedderSpec, isNotNull);

      await EmbeddingModelDownloadService(model: model).deleteModel();

      expect(FlutterEdgeAi.activeEmbedderSpec, isNull);
      expect(await FlutterEdgeAi.isModelInstalled(model.filename), isFalse);
      expect(
        await FlutterEdgeAi.isModelInstalled(model.tokenizerFilename!),
        isFalse,
      );
    });

    test(
      'the delete dialog says the active model\'s tokenizer goes too',
      () async {
        await installEmbedder(model.filename, model.tokenizerFilename!);
        addTearDown(FlutterEdgeAi.uninstallEmbedder);

        expect(
          await DownloadedModelDeleter.willUninstallTokenizer(model.filename),
          isTrue,
        );
      },
    );

    test('the active model\'s tokenizer row removes the model too, and the '
        'dialog says so', () async {
      await installEmbedder(model.filename, model.tokenizerFilename!);
      final tokenizer = model.tokenizerFilename!;
      expect(
        DownloadedModelDeleter.willUninstallModelWithTokenizer(tokenizer),
        isTrue,
      );

      await DownloadedModelDeleter.delete(tokenizer);

      expect(FlutterEdgeAi.activeEmbedderSpec, isNull);
      expect(await FlutterEdgeAi.isModelInstalled(model.filename), isFalse);
      expect(await FlutterEdgeAi.isModelInstalled(tokenizer), isFalse);
      expect(
        DownloadedModelDeleter.willUninstallModelWithTokenizer(tokenizer),
        isFalse,
      );
    });

    test('a delete that fails reaches the caller', () async {
      // Nothing is installed: core has no record to uninstall.
      await expectLater(
        EmbeddingModelDownloadService(model: model).deleteModel(),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Model not found: ${model.filename}'),
          ),
        ),
      );
    });
  });
}

final class _Embedding extends EmbeddingBackendProvider {
  @override
  String get name => 'FakeEmbedding';

  @override
  bool canHandle(EmbeddingModelSpec spec) => true;

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) async => throw UnimplementedError('not loaded here');
}

class _Stt implements SttBackendProvider {
  @override
  String get name => 'FakeSTT';
  @override
  int get priority => 0;
  @override
  bool canHandle(SttModelSpec spec) => true;
  @override
  Future<SpeechRecognizer> createModel(
    SttModelSpec spec,
    RuntimeConfig config,
  ) async => throw UnimplementedError('not loaded here');
}

class _Tts implements TtsBackendProvider {
  @override
  String get name => 'FakeTTS';
  @override
  int get priority => 0;
  @override
  bool canHandle(TtsModelSpec spec) => true;
  @override
  Future<SpeechSynthesizer> createModel(
    TtsModelSpec spec,
    RuntimeConfig config,
  ) async => throw UnimplementedError('not loaded here');
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationDocumentsPath() async => '$root/docs';
  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
  @override
  Future<String?> getTemporaryPath() async => '$root/tmp';
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
}
