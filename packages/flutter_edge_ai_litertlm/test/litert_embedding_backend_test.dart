// `LiteRtEmbeddingBackend` (native arm): what it claims, how describe() routes
// on the file core opens, what it refuses, and what it hands core. describe()
// is pure, so every test inspects a descriptor and nothing spawns a worker or
// opens a native library.

import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/foundation.dart' show DebugPrintCallback, debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_edge_ai_litertlm/src/embedding/embedding_cache_dir.dart';
import 'package:flutter_edge_ai_litertlm/src/embedding/litert_embedding_pass.dart';
import 'package:flutter_edge_ai_litertlm/src/embedding/litert_lm_embedding_pass.dart';
import 'package:flutter_edge_ai_litertlm/src/embedding/litert_lm_npu.dart';
import 'package:flutter_edge_ai_litertlm/src/embedding/weight_cache_notice.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;
import 'package:flutter_edge_ai_litertlm/src/flutter_npu_platform.dart';
// ignore: implementation_imports — builds the tokenizer-less spec only core builds
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show embeddingSpecWithoutTokenizerFile;
import 'package:flutter_test/flutter_test.dart';

import 'litertlm_container_fixture.dart';
import 'package:litertlm_dart/internal.dart' hide ActivationDataType;

EmbeddingModelSpec _tflite({String model = 'gemma.tflite'}) =>
    EmbeddingModelSpec(
      name: 'embeddinggemma',
      modelSource: ModelSource.file('/models/$model'),
      tokenizerSource: ModelSource.file('/models/t.model'),
    );

EmbeddingModelSpec _bundle({String model = 'eg2.litertlm'}) =>
    EmbeddingModelSpec(
      name: 'embeddinggemma-2',
      modelSource: ModelSource.file('/models/$model'),
    );

RuntimeConfig _config(
  String modelPath, {
  String? tokenizerPath,
  bool supportImage = false,
  bool supportAudio = false,
  PreferredBackend? preferredBackend,
}) => RuntimeConfig(
  maxTokens: 0,
  modelPath: modelPath,
  tokenizerPath: tokenizerPath,
  supportImage: supportImage,
  supportAudio: supportAudio,
  preferredBackend: preferredBackend,
);

/// Container headers of the real bundles (test/ffi/fixtures/README.md).
const _header270m = 'test/ffi/fixtures/embeddinggemma2_270m_header.litertlm';
const _header440m = 'test/ffi/fixtures/embeddinggemma2_440m_header.litertlm';
const _header740m = 'test/ffi/fixtures/embeddinggemma2_740m_header.litertlm';
const _header740mCoreAi =
    'test/ffi/fixtures/embeddinggemma2_740m_coreai_header.litertlm';

Matcher _loadRefusal(String engine, Object message) => throwsA(
  isA<EmbeddingLoadException>()
      .having((e) => e.engine, 'engine', engine)
      .having((e) => e.message, 'message', message),
);

/// path_provider's channel, as `flutter test` reaches it (no plugin
/// registration in a host test).
const _pathProvider = MethodChannel('plugins.flutter.io/path_provider');

/// Where the bundles describe() reads live: describe() reads the first KB of
/// a `.litertlm` to tell a per-SoC NPU bundle from the generic one.
late String bundles;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const backend = LiteRtEmbeddingBackend();
  late _CountingTokenizers tokenizers;
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('litert_backend_test_');
    bundles = root.path;
    final generic = eg2Container(vision: true);
    File('$bundles/eg2.litertlm').writeAsBytesSync(generic);
    File('$bundles/EG2.LITERTLM').writeAsBytesSync(generic);
    File('$bundles/eg2_text.litertlm').writeAsBytesSync(eg2Container());
    File(
      '$bundles/eg2_audio.litertlm',
    ).writeAsBytesSync(eg2Container(vision: true, audio: true));
    File(
      '$bundles/eg2_npu.litertlm',
    ).writeAsBytesSync(eg2Container(textStamp: ('Qualcomm', 'SM8850')));
    File(
      '$bundles/eg2_ptl.litertlm',
    ).writeAsBytesSync(eg2Container(textStamp: ('IntelOpenVINO', 'PTL')));
    // litert-community's Core AI 740m: every encoder compiled for the
    // Neural Engine, the vision and audio ones declared for the NPU alone.
    File('$bundles/eg2_coreai.litertlm').writeAsBytesSync(
      eg2Container(
        textStamp: ('Apple', 'APPLE_SILICON'),
        vision: true,
        visionStamp: ('Apple', 'APPLE_SILICON'),
        visionConstraint: 'npu',
        audio: true,
        audioStamp: ('Apple', 'APPLE_SILICON'),
        audioConstraint: 'npu',
      ),
    );
    File('$bundles/eg2_npu_audio.litertlm').writeAsBytesSync(
      eg2Container(
        textStamp: ('Qualcomm', 'SM8850'),
        vision: true,
        audio: true,
      ),
    );
    tokenizers = _CountingTokenizers();
    EmbeddingTokenizerRegistry.instance.registerAll([tokenizers]);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          _pathProvider,
          (call) async => switch (call.method) {
            'getApplicationCacheDirectory' => '/cache',
            'getApplicationSupportDirectory' => '/support',
            _ => null,
          },
        );
  });
  tearDown(() {
    root.deleteSync(recursive: true);
    EmbeddingTokenizerRegistry.instance.reset();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProvider, null);
  });

  test('identity', () {
    expect(backend.name, 'LiteRT Embedding');
    expect(backend.priority, 0);
  });

  test('needsTokenizerFile: a .tflite needs one, a .litertlm bundle does '
      'not, by the file name', () {
    expect(backend.needsTokenizerFile(_tflite()), isTrue);
    expect(backend.needsTokenizerFile(_tflite(model: 'gecko.TFLITE')), isTrue);
    expect(backend.needsTokenizerFile(_bundle()), isFalse);
    expect(backend.needsTokenizerFile(_bundle(model: 'EG2.LiteRtLm')), isFalse);
  });

  group('canHandle', () {
    test('claims a two-file spec and a .litertlm bundle, any case', () {
      expect(backend.canHandle(_tflite()), isTrue);
      expect(backend.canHandle(_bundle()), isTrue);
      expect(backend.canHandle(_bundle(model: 'EG2.LiteRTLM')), isTrue);
    });

    test('declines the MediaPipe connector\'s reserved mediapipe- names '
        '(its EG2 files), whatever the file type', () {
      expect(
        backend.canHandle(_bundle(model: 'mediapipe-retrieval__eg2.litertlm')),
        isFalse,
      );
      expect(
        backend.canHandle(_tflite(model: 'mediapipe-text__use.tflite')),
        isFalse,
      );
    });

    test('leaves a .tflite without a tokenizer file to its own engine', () {
      expect(
        backend.canHandle(
          embeddingSpecWithoutTokenizerFile(
            name: 'mobilenet',
            modelSource: ModelSource.network(
              'https://h/mobilenet_v3_small.tflite',
            ),
          ),
        ),
        isFalse,
      );
    });
  });

  group('describe() on a .tflite spec', () {
    Future<EmbeddingPassDescriptor<Object>> describe({
      bool supportImage = false,
      bool supportAudio = false,
    }) => backend.describe(
      _tflite(),
      _config(
        '/data/gemma.tflite',
        tokenizerPath: '/data/t.model',
        supportImage: supportImage,
        supportAudio: supportAudio,
      ),
    );

    test('hands core the opened paths and the registry\'s tokenizer', () async {
      final descriptor = await describe();
      final config = descriptor.config as LiteRtEmbeddingConfig;
      expect(config.modelPath, '/data/gemma.tflite');
      expect(config.tokenizerPath, '/data/t.model');
      expect(
        identical(config.tokenizerFactory, _tokenize),
        isTrue,
        reason: 'the tokenizer is asked for, not named',
      );
      expect(descriptor.engineTag, 'LiteRT');
    });

    test('declares CPU, so EmbeddingModel.activeBackend is not null', () async {
      // The only place LiteRT's answer comes from. Delete it and
      // `getActiveEmbedder(preferredBackend:)` is unanswerable again in the one
      // build where the debug notice does not exist.
      expect((await describe()).activeBackend, PreferredBackend.cpu);
    });

    test('builds the .tflite pass', () async {
      expect((await describe()).build(), isA<LiteRtEmbeddingPass>());
    });

    test('refuses declared images or audio: the model is text-only', () async {
      for (final (image, audio) in [(true, false), (false, true)]) {
        await expectLater(
          describe(supportImage: image, supportAudio: audio),
          _loadRefusal('LiteRT', 'gemma.tflite is a text-only model'),
        );
      }
    });
  });

  group('describe() on a .litertlm bundle', () {
    test(
      'hands core the EmbeddingGemma 2 pass: the opened file, the '
      'engine-owned cache base in the platform cache directory, CPU',
      () async {
        final descriptor = await backend.describe(
          _bundle(),
          _config('$bundles/eg2.litertlm'),
        );
        expect(descriptor.engineTag, 'LiteRT-LM');
        expect(descriptor.activeBackend, PreferredBackend.cpu);
        final config = descriptor.config as LiteRtLmEmbeddingConfig;
        expect(config.modelPath, '$bundles/eg2.litertlm');
        // The platform cache directory, never application support: iOS backs
        // that up to iCloud and Android Auto Backup caps it at 25 MB per app,
        // while a purged cache is rebuilt at the next engine create.
        expect(config.cacheBase, '/cache/flutter_edge_ai/emb');
        expect(config.declaredMedia, isEmpty);
        expect(config.numThreads, isNull);
        expect(descriptor.build(), isA<LiteRtLmEmbeddingPass>());
      },
    );

    test('the cache base is under the injected cache directory', () async {
      liteRtEmbeddingCacheDirectory = () async => '/injected';
      addTearDown(
        () => liteRtEmbeddingCacheDirectory = applicationCacheDirectoryPath,
      );
      final descriptor = await backend.describe(
        _bundle(),
        _config('$bundles/eg2.litertlm'),
      );
      final config = descriptor.config as LiteRtLmEmbeddingConfig;
      expect(config.cacheBase, '/injected/flutter_edge_ai/emb');
    });

    test('never asks the tokenizer registry', () async {
      await backend.describe(_bundle(), _config('$bundles/eg2.litertlm'));
      expect(tokenizers.asked, 0);
    });

    test(
      'declared images reach the pass, with the default budget of 140; '
      'whether the bundle has a vision encoder is the pass\'s question',
      () async {
        final descriptor = await backend.describe(
          _bundle(),
          _config('$bundles/eg2.litertlm', supportImage: true),
        );
        final config = descriptor.config as LiteRtLmEmbeddingConfig;
        expect(config.declaredMedia, {EmbedderModality.image});
        expect(config.visionTokensPerImage, 140);
        expect(descriptor.activeBackend, PreferredBackend.cpu);
        expect(tokenizers.asked, 0);
      },
    );

    test('visionTokensPerImage: 70 is the opt-in budget', () async {
      final descriptor =
          await const LiteRtEmbeddingBackend(visionTokensPerImage: 70).describe(
            _bundle(),
            _config('$bundles/eg2.litertlm', supportImage: true),
          );
      expect(
        (descriptor.config as LiteRtLmEmbeddingConfig).visionTokensPerImage,
        70,
      );
    });

    test('requireWeightCache is off by default and reaches the pass when '
        'set', () async {
      final lenient = await backend.describe(
        _bundle(),
        _config('$bundles/eg2.litertlm'),
      );
      expect(
        (lenient.config as LiteRtLmEmbeddingConfig).requireWeightCache,
        isFalse,
      );
      final strict = await const LiteRtEmbeddingBackend(
        requireWeightCache: true,
      ).describe(_bundle(), _config('$bundles/eg2.litertlm'));
      expect(
        (strict.config as LiteRtLmEmbeddingConfig).requireWeightCache,
        isTrue,
      );
      expect(strict.activeBackend, PreferredBackend.cpu);
    });

    test('needs no tokenizer provider at all: an EG2-only app registers '
        'none', () async {
      EmbeddingTokenizerRegistry.instance.reset();
      final descriptor = await backend.describe(
        _bundle(),
        _config('$bundles/eg2.litertlm'),
      );
      expect(descriptor.config, isA<LiteRtLmEmbeddingConfig>());
    });
  });

  group('requireWeightCache where it cannot apply is said once per isolate, '
      'in debug builds', () {
    const strict = LiteRtEmbeddingBackend(requireWeightCache: true);
    late List<String> logged;
    late DebugPrintCallback original;

    setUp(() {
      resetRequireWeightCacheNotice();
      logged = [];
      original = debugPrint;
      debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
    });
    tearDown(() {
      debugPrint = original;
      edgeAiLogLevel = EdgeAiLogLevel.info;
      resetRequireWeightCacheNotice();
    });

    Iterable<String> notices() =>
        logged.where((line) => line.contains('requireWeightCache'));

    Future<void> describeTflite(LiteRtEmbeddingBackend b) => b.describe(
      _tflite(),
      _config('/data/gemma.tflite', tokenizerPath: '/data/t.model'),
    );

    Future<void> describeNpu(
      LiteRtEmbeddingBackend b, {
      String model = 'eg2_npu.litertlm',
      bool supportAudio = false,
    }) => b.describe(
      _bundle(model: model),
      _config(
        '$bundles/$model',
        preferredBackend: PreferredBackend.npu,
        supportAudio: supportAudio,
      ),
    );

    test(
      'on the NPU the 740m\'s audio tower is named cpu whether or not audio '
      'is declared; a bundle without one names none, and vision never',
      () async {
        liteRtLmNpuHost = _QualcommAndroid();
        addTearDown(() => liteRtLmNpuHost = flutterNpuHost);
        for (final (model, audio, tower) in [
          ('eg2_npu_audio.litertlm', false, true),
          ('eg2_npu_audio.litertlm', true, true),
          ('eg2_npu.litertlm', false, false),
        ]) {
          final d = await backend.describe(
            _bundle(model: model),
            _config(
              '$bundles/$model',
              preferredBackend: PreferredBackend.npu,
              supportAudio: audio,
            ),
          );
          final config = d.config as LiteRtLmEmbeddingConfig;
          expect(config.npuTarget, isNotNull, reason: model);
          expect(config.audioTowerOnCpu, tower, reason: '$model audio=$audio');
          expect(config.visionTowerOnCpu, isFalse, reason: model);
        }
      },
    );

    test('a .tflite embedder: said once, however many loads', () async {
      await describeTflite(strict);
      await describeTflite(strict);
      expect(notices(), [
        allOf(
          contains('does not apply to this load'),
          contains('gemma.tflite'),
          contains('.tflite'),
        ),
      ]);
    });

    test('an NPU load without declared audio is said; a CPU load, an NPU '
        'load with declared audio and the flag off say nothing', () async {
      liteRtLmNpuHost = _QualcommAndroid();
      addTearDown(() => liteRtLmNpuHost = flutterNpuHost);

      await strict.describe(_bundle(), _config('$bundles/eg2.litertlm'));
      await describeNpu(
        strict,
        model: 'eg2_npu_audio.litertlm',
        supportAudio: true,
      );
      await describeNpu(backend);
      await describeTflite(backend);
      expect(notices(), isEmpty);

      await describeNpu(strict);
      expect(notices(), [
        allOf(
          contains('does not apply to this load'),
          contains('eg2_npu.litertlm'),
          contains('NPU'),
        ),
      ]);
    });

    test('the Apple Core AI 740m with declared audio under the flag is said: '
        'every tower runs on the NPU, so nothing is checked', () async {
      liteRtLmNpuHost = _CoreAiMac();
      addTearDown(() => liteRtLmNpuHost = flutterNpuHost);
      await describeNpu(
        strict,
        model: 'eg2_coreai.litertlm',
        supportAudio: true,
      );
      expect(notices(), [
        allOf(
          contains('does not apply to this load'),
          contains('eg2_coreai.litertlm'),
          contains('no audio tower on the CPU'),
          contains('the Apple Core AI 740m runs all of them there'),
        ),
      ]);
    });

    test('with logging off the one shot is not spent: raised later, the line '
        'still comes', () async {
      edgeAiLogLevel = EdgeAiLogLevel.none;
      await describeTflite(strict);
      expect(notices(), isEmpty);
      edgeAiLogLevel = EdgeAiLogLevel.info;
      await describeTflite(strict);
      expect(notices(), hasLength(1));
    });
  });

  group('describe() places the bundle from its own bytes: CPU or its NPU, '
      'never a switch', () {
    test('the generic bundle runs on CPU for every request but npu, on a '
        'host without GPU embeddings', () async {
      // Pinned: on a Windows or Linux x64 runner gpu goes to the GPU (the
      // GPU group below).
      liteRtLmNpuHost = _QualcommAndroid();
      addTearDown(() => liteRtLmNpuHost = flutterNpuHost);
      for (final requested in [
        null,
        PreferredBackend.cpu,
        PreferredBackend.gpu,
      ]) {
        final descriptor = await backend.describe(
          _bundle(),
          _config('$bundles/eg2.litertlm', preferredBackend: requested),
        );
        expect(descriptor.activeBackend, PreferredBackend.cpu);
        final config = descriptor.config as LiteRtLmEmbeddingConfig;
        expect(config.npuTarget, isNull);
        expect(config.npuDispatchDir, isNull);
        expect(config.backend, BackendKind.cpu);
      }
    });

    test('the generic bundle with npu is refused, naming the per-SoC '
        'bundles', () async {
      await expectLater(
        backend.describe(
          _bundle(),
          _config(
            '$bundles/eg2.litertlm',
            preferredBackend: PreferredBackend.npu,
          ),
        ),
        _loadRefusal(
          'LiteRT-LM',
          allOf(contains('generic EmbeddingGemma 2 bundle'), contains('NPU')),
        ),
      );
    });

    test('a per-SoC bundle without npu is refused — detected from its bytes, '
        'whatever its name', () async {
      // Named like a generic bundle on purpose: the name says nothing.
      File('$bundles/eg2_npu.litertlm').copySync('$bundles/plain.litertlm');
      for (final requested in [
        null,
        PreferredBackend.cpu,
        PreferredBackend.gpu,
      ]) {
        await expectLater(
          backend.describe(
            _bundle(model: 'plain.litertlm'),
            _config('$bundles/plain.litertlm', preferredBackend: requested),
          ),
          _loadRefusal(
            'LiteRT-LM',
            allOf(
              contains('compiled for the Qualcomm SM8850 NPU'),
              contains('PreferredBackend.npu'),
            ),
          ),
        );
      }
    });

    test(
      'a Qualcomm per-SoC bundle with npu on this host is refused unless the '
      'host is Qualcomm Android or Linux arm64',
      () async {
        await expectLater(
          backend.describe(
            _bundle(model: 'eg2_npu.litertlm'),
            _config(
              '$bundles/eg2_npu.litertlm',
              preferredBackend: PreferredBackend.npu,
            ),
          ),
          _loadRefusal(
            'LiteRT-LM',
            allOf(
              contains(switch (Abi.current()) {
                // A host with an NPU vendor of its own names it; the others
                // name where EmbeddingGemma 2 runs on an NPU at all.
                Abi.windowsX64 => 'runs Intel NPU bundles only',
                Abi.macosArm64 => 'runs Apple Core AI NPU bundles only',
                _ =>
                  'Qualcomm Android and Qualcomm Linux arm64, and on Google '
                      'Tensor G5/G6 Android devices, and on MediaTek Dimensity '
                      'Android devices, and on Intel NPUs with Windows x64, '
                      'and on Apple Core AI on macOS arm64, only',
              }),
              contains('${Abi.current()}'),
            ),
          ),
        );
      },
      skip: '${Abi.current()}' == 'linux_arm64'
          ? 'a linux_arm64 host may have a Qualcomm NPU'
          : false,
    );

    test('a per-SoC bundle with npu where the NPU can run it hands the pass '
        'its target and dispatch directory, and declares npu', () async {
      liteRtLmNpuHost = _QualcommAndroid();
      addTearDown(() => liteRtLmNpuHost = flutterNpuHost);
      final descriptor = await backend.describe(
        _bundle(model: 'eg2_npu.litertlm'),
        _config(
          '$bundles/eg2_npu.litertlm',
          preferredBackend: PreferredBackend.npu,
          supportImage: true,
        ),
      );
      expect(descriptor.activeBackend, PreferredBackend.npu);
      final config = descriptor.config as LiteRtLmEmbeddingConfig;
      expect(
        config.npuTarget,
        const NpuStamp(vendor: 'Qualcomm', soc: 'SM8850'),
      );
      expect(config.npuDispatchDir, '/data/app/npu');
      expect(config.backend, BackendKind.npu);
      expect(config.declaredMedia, {EmbedderModality.image});
      expect(config.cacheBase, '/cache/flutter_edge_ai/emb');
    });

    test('an Intel per-SoC bundle with npu on Windows x64 hands the pass its '
        'target and the directory beside the executable', () async {
      liteRtLmNpuHost = _IntelWindows();
      addTearDown(() => liteRtLmNpuHost = flutterNpuHost);
      final descriptor = await backend.describe(
        _bundle(model: 'eg2_ptl.litertlm'),
        _config(
          '$bundles/eg2_ptl.litertlm',
          preferredBackend: PreferredBackend.npu,
        ),
      );
      expect(descriptor.activeBackend, PreferredBackend.npu);
      final config = descriptor.config as LiteRtLmEmbeddingConfig;
      expect(
        config.npuTarget,
        const NpuStamp(vendor: 'IntelOpenVINO', soc: 'PTL'),
      );
      expect(config.npuDispatchDir, r'C:\Apps\demo');
      expect(config.backend, BackendKind.npu);
    });

    test('the Apple Core AI 740m with npu on macOS arm64: its vision and audio '
        'towers, declared for the NPU alone, run on the NPU (never named '
        'cpu)', () async {
      liteRtLmNpuHost = _CoreAiMac();
      addTearDown(() => liteRtLmNpuHost = flutterNpuHost);
      final descriptor = await backend.describe(
        _bundle(model: 'eg2_coreai.litertlm'),
        _config(
          '$bundles/eg2_coreai.litertlm',
          preferredBackend: PreferredBackend.npu,
          supportImage: true,
          supportAudio: true,
        ),
      );
      expect(descriptor.activeBackend, PreferredBackend.npu);
      final config = descriptor.config as LiteRtLmEmbeddingConfig;
      expect(
        config.npuTarget,
        const NpuStamp(vendor: 'Apple', soc: 'APPLE_SILICON'),
      );
      expect(config.audioTowerOnCpu, isFalse);
      expect(config.audioTowerOnNpu, isTrue);
      expect(config.visionTowerOnCpu, isFalse);
      // The per-SoC Qualcomm 740m keeps its audio tower on the CPU.
      liteRtLmNpuHost = _QualcommAndroid();
      final qualcomm = await backend.describe(
        _bundle(model: 'eg2_npu_audio.litertlm'),
        _config(
          '$bundles/eg2_npu_audio.litertlm',
          preferredBackend: PreferredBackend.npu,
          supportAudio: true,
        ),
      );
      final q = qualcomm.config as LiteRtLmEmbeddingConfig;
      expect(q.audioTowerOnCpu, isTrue);
      expect(q.audioTowerOnNpu, isFalse);
    });

    test('an Intel per-SoC bundle with npu on Qualcomm Android is refused '
        'before the Qualcomm stack is prepared', () async {
      final host = _QualcommAndroid();
      liteRtLmNpuHost = host;
      addTearDown(() => liteRtLmNpuHost = flutterNpuHost);
      await expectLater(
        backend.describe(
          _bundle(model: 'eg2_ptl.litertlm'),
          _config(
            '$bundles/eg2_ptl.litertlm',
            preferredBackend: PreferredBackend.npu,
          ),
        ),
        _loadRefusal('LiteRT-LM', contains('Intel ones run on windows_x64')),
      );
      expect(host.prepared, isFalse);
    });

    test('a bundle describe() cannot read is refused, not guessed', () async {
      await expectLater(
        backend.describe(
          _bundle(model: 'gone.litertlm'),
          _config('$bundles/gone.litertlm'),
        ),
        _loadRefusal('LiteRT-LM', startsWith('could not read gone.litertlm')),
      );
      File('$bundles/junk.litertlm').writeAsBytesSync(List.filled(64, 3));
      await expectLater(
        backend.describe(
          _bundle(model: 'junk.litertlm'),
          _config('$bundles/junk.litertlm'),
        ),
        _loadRefusal(
          'LiteRT-LM',
          startsWith('junk.litertlm is not a readable .litertlm bundle'),
        ),
      );
    });
  });

  group('visionTokensPerImage: 140 or 70, anything else refused in describe() '
      '(D25)', () {
    // Natively 200 and 280 fail to load, while 1, 35, 100 and 141 are
    // accepted SILENTLY and change the vectors (measured): refused in Dart.
    for (final budget in [0, -1, 1, 35, 69, 71, 100, 139, 141, 200, 280]) {
      test('$budget is refused, before routing and before the tokenizer '
          'registry', () async {
        final misconfigured = LiteRtEmbeddingBackend(
          visionTokensPerImage: budget,
        );
        await expectLater(
          misconfigured.describe(
            _bundle(),
            _config('$bundles/eg2.litertlm', supportImage: true),
          ),
          _loadRefusal(
            'LiteRT-LM',
            allOf(
              contains('visionTokensPerImage: $budget'),
              contains('140'),
              contains('70'),
            ),
          ),
        );
        // Text-only use and a .tflite model too: a backend configured with an
        // unsupported budget is refused wherever it is used, not first on the
        // day an image arrives.
        await expectLater(
          misconfigured.describe(_bundle(), _config('$bundles/eg2.litertlm')),
          throwsA(isA<EmbeddingLoadException>()),
        );
        await expectLater(
          misconfigured.describe(
            _tflite(),
            _config('/data/gemma.tflite', tokenizerPath: '/data/t.model'),
          ),
          _loadRefusal('LiteRT', contains('visionTokensPerImage: $budget')),
        );
        expect(tokenizers.asked, 0);
      });
    }
  });

  group('describe() routes on the file core opens', () {
    test('declared audio on a bundle with an audio encoder (the 740m\'s '
        'section types) reaches the pass, with or without images', () async {
      for (final image in [false, true]) {
        final descriptor = await backend.describe(
          _bundle(),
          _config(
            '$bundles/eg2_audio.litertlm',
            supportImage: image,
            supportAudio: true,
          ),
        );
        final config = descriptor.config as LiteRtLmEmbeddingConfig;
        expect(config.declaredMedia, {
          EmbedderModality.audio,
          if (image) EmbedderModality.image,
        });
        expect(descriptor.activeBackend, PreferredBackend.cpu);
      }
      expect(tokenizers.asked, 0);
    });

    test('declared audio on a bundle without an audio encoder (the 270m and '
        'the 440m, whose ModelInfo claims audio) is refused in describe(), '
        'naming the 740m — before core closes the embedder it holds', () async {
      for (final name in ['eg2_text.litertlm', 'eg2.litertlm']) {
        await expectLater(
          backend.describe(
            _bundle(),
            _config('$bundles/$name', supportAudio: true),
          ),
          _loadRefusal(
            'LiteRT-LM',
            '$name has no audio encoder; install embeddinggemma-2-740m',
          ),
        );
        // Text from the same bundle still describes: the audio check runs
        // only for declared audio.
        await backend.describe(_bundle(), _config('$bundles/$name'));
      }
    });

    test('on the real bundles\' headers the audio check reads the 740m as '
        'having an audio encoder and the 270m and the 440m as not', () {
      requireLiteRtLmAudioEncoderForCore(_header740m);
      for (final header in [_header270m, _header440m]) {
        expect(
          () => requireLiteRtLmAudioEncoderForCore(header),
          throwsA(
            isA<EmbeddingLoadException>().having(
              (e) => e.message,
              'message',
              contains('has no audio encoder'),
            ),
          ),
        );
      }
    });

    test('declared audio on a container it cannot read is a load failure, '
        'never "no audio"', () async {
      await expectLater(
        backend.describe(
          _bundle(),
          _config('/data/missing.litertlm', supportAudio: true),
        ),
        _loadRefusal(
          'LiteRT-LM',
          startsWith('could not read the container of missing.litertlm'),
        ),
      );
    });

    test('a .tflite model with declared audio is still a text-only '
        'model', () async {
      await expectLater(
        backend.describe(
          _tflite(),
          _config(
            '/data/gemma.tflite',
            tokenizerPath: '/data/t.model',
            supportAudio: true,
          ),
        ),
        _loadRefusal('LiteRT', contains('text-only')),
      );
    });

    test('the suffix is matched without regard to case', () async {
      final descriptor = await backend.describe(
        _bundle(model: 'EG2.LITERTLM'),
        _config('$bundles/EG2.LITERTLM'),
      );
      expect(descriptor.config, isA<LiteRtLmEmbeddingConfig>());
      expect(tokenizers.asked, 0);
    });

    test('an opened file that disagrees with the spec is identity corrupt, '
        'both ways', () async {
      await expectLater(
        backend.describe(
          _tflite(),
          _config('$bundles/eg2.litertlm', tokenizerPath: '/data/t.model'),
        ),
        _loadRefusal('LiteRT-LM', startsWith('identity corrupt')),
      );
      await expectLater(
        backend.describe(_bundle(), _config('/data/gemma.tflite')),
        _loadRefusal('LiteRT', startsWith('identity corrupt')),
      );
      expect(tokenizers.asked, 0);
    });

    test('a .tflite spec with no resolved tokenizer path is identity '
        'corrupt', () async {
      await expectLater(
        backend.describe(_tflite(), _config('/data/gemma.tflite')),
        _loadRefusal('LiteRT', startsWith('identity corrupt')),
      );
    });
  });

  group(
    'EmbeddingGemma 2 on the GPU (Linux x64, Windows x64, macOS arm64)',
    () {
      void hostIs(LiteRtLmNpuHost host) {
        liteRtLmNpuHost = host;
        addTearDown(() => liteRtLmNpuHost = flutterNpuHost);
      }

      // eg2_text.litertlm is the 270m's shape: text encoder and embedder only.
      Future<EmbeddingPassDescriptor<Object>> describeGpu({
        LiteRtEmbeddingBackend b = backend,
        String model = 'eg2_text.litertlm',
        bool supportImage = false,
        bool supportAudio = false,
      }) => b.describe(
        _bundle(model: model),
        _config(
          '$bundles/$model',
          preferredBackend: PreferredBackend.gpu,
          supportImage: supportImage,
          supportAudio: supportAudio,
        ),
      );

      for (final host in [_IntelWindows(), _LinuxX64(), _AppleMac()]) {
        test('${host.abi}: a bundle honours gpu, a .tflite spec does not', () {
          hostIs(host);
          expect(backend.honouredBackends(_bundle()), {
            PreferredBackend.cpu,
            PreferredBackend.gpu,
            PreferredBackend.npu,
          });
          expect(backend.honouredBackends(_tflite()), {
            PreferredBackend.cpu,
            PreferredBackend.npu,
          });
        });
      }

      for (final host in [_LinuxX64(), _IntelWindows(), _AppleMac()]) {
        test('${host.abi}: gpu runs each bundle measured there on the GPU and '
            'refuses the others naming the missing run; cpu and unset still '
            'load on CPU', () async {
          hostIs(host);
          final measured = liteRtLmEmbeddingGpuMeasured[host.abi]!;
          for (final (model, image, audio, bundle) in [
            ('eg2_text.litertlm', false, false, LiteRtLmEg2Bundle.text270m),
            ('eg2.litertlm', true, false, LiteRtLmEg2Bundle.textVision440m),
            (
              'eg2_audio.litertlm',
              true,
              true,
              LiteRtLmEg2Bundle.textVisionAudio740m,
            ),
          ]) {
            final asked = describeGpu(
              model: model,
              supportImage: image,
              supportAudio: audio,
            );
            if (measured.contains(bundle)) {
              final d = await asked;
              final config = d.config as LiteRtLmEmbeddingConfig;
              expect(d.activeBackend, PreferredBackend.gpu, reason: model);
              expect(config.gpu, isTrue, reason: model);
              expect(config.npuTarget, isNull, reason: model);
            } else {
              await expectLater(
                asked,
                _loadRefusal(
                  'LiteRT-LM',
                  allOf(
                    contains('on ${host.abi} has run with'),
                    contains('$model is ${bundle.label}, not run on this GPU'),
                    contains('preferredBackend: cpu'),
                  ),
                ),
                reason: model,
              );
            }
          }
          for (final requested in [null, PreferredBackend.cpu]) {
            final d = await backend.describe(
              _bundle(),
              _config('$bundles/eg2.litertlm', preferredBackend: requested),
            );
            expect(d.activeBackend, PreferredBackend.cpu, reason: '$requested');
            expect((d.config as LiteRtLmEmbeddingConfig).gpu, isFalse);
          }
        });
      }

      test('what each host has run on the GPU: Linux all three, Windows the '
          '270m, macOS the 270m and the 740m', () {
        expect(
          liteRtLmEmbeddingGpuMeasured.keys.toSet(),
          liteRtLmEmbeddingGpuAbis,
        );
        expect(liteRtLmEmbeddingGpuMeasured['windows_x64'], {
          LiteRtLmEg2Bundle.text270m,
        });
        expect(liteRtLmEmbeddingGpuMeasured['macos_arm64'], {
          LiteRtLmEg2Bundle.text270m,
          LiteRtLmEg2Bundle.textVisionAudio740m,
        });
        expect(
          liteRtLmEmbeddingGpuMeasured['linux_x64'],
          LiteRtLmEg2Bundle.values.toSet(),
        );
      });

      test(
        'elsewhere a bundle keeps the default and gpu runs on CPU',
        () async {
          hostIs(_QualcommAndroid());
          expect(backend.honouredBackends(_bundle()), {
            PreferredBackend.cpu,
            PreferredBackend.npu,
          });
          final d = await describeGpu();
          expect(d.activeBackend, PreferredBackend.cpu);
          expect((d.config as LiteRtLmEmbeddingConfig).gpu, isFalse);
        },
      );

      test('images on the GPU with the 270m are refused before the held '
          'embedder closes, naming the bundle with a vision encoder', () async {
        hostIs(_LinuxX64());
        await expectLater(
          describeGpu(supportImage: true),
          _loadRefusal(
            'LiteRT-LM',
            allOf(
              contains('has no vision encoder'),
              contains('embeddinggemma-2-text-vision-440m'),
              isNot(contains('preferredBackend: cpu')),
            ),
          ),
        );
      });

      test('a bundle with vision or audio towers runs its text tower on the '
          'GPU and names each present tower cpu, declared or not', () async {
        hostIs(_LinuxX64());
        for (final (model, image, audio, vision, audioTower) in [
          ('eg2_text.litertlm', false, false, false, false),
          ('eg2.litertlm', false, false, true, false),
          ('eg2.litertlm', true, false, true, false),
          ('eg2_audio.litertlm', false, false, true, true),
          ('eg2_audio.litertlm', true, true, true, true),
        ]) {
          final d = await describeGpu(
            model: model,
            supportImage: image,
            supportAudio: audio,
          );
          final config = d.config as LiteRtLmEmbeddingConfig;
          final reason = '$model image=$image audio=$audio';
          expect(d.activeBackend, PreferredBackend.gpu, reason: reason);
          expect(config.gpu, isTrue, reason: reason);
          expect(config.visionTowerOnCpu, vision, reason: reason);
          expect(config.audioTowerOnCpu, audioTower, reason: reason);
        }
      });

      test('a CPU load names no tower', () async {
        final d = await backend.describe(
          _bundle(model: 'eg2_audio.litertlm'),
          _config('$bundles/eg2_audio.litertlm', supportAudio: true),
        );
        final config = d.config as LiteRtLmEmbeddingConfig;
        expect(config.visionTowerOnCpu, isFalse);
        expect(config.audioTowerOnCpu, isFalse);
      });

      test(
        'on the real headers: the 270m has no media tower, the 440m a vision '
        'tower, the 740m vision and audio',
        () {
          expect(readLiteRtLmMediaTowers(_header270m), liteRtLmNoMediaTowers);
          expect(readLiteRtLmMediaTowers(_header440m), (
            vision: true,
            audio: false,
            audioOnNpuOnly: false,
          ));
          expect(readLiteRtLmMediaTowers(_header740m), (
            vision: true,
            audio: true,
            audioOnNpuOnly: false,
          ));
          // litert-community's Core AI 740m: its audio encoder declares
          // `backend_constraint: npu`, so it stays on the NPU.
          expect(readLiteRtLmMediaTowers(_header740mCoreAi), (
            vision: true,
            audio: true,
            audioOnNpuOnly: true,
          ));
        },
      );

      test('audioOnNpuOnly reads the audio tower\'s constraint, not the '
          'vision tower\'s', () {
        final audioNpu = '$bundles/eg2_audio_npu_only.litertlm';
        File(audioNpu).writeAsBytesSync(
          eg2Container(vision: true, audio: true, audioConstraint: 'npu'),
        );
        final visionNpu = '$bundles/eg2_vision_npu_only.litertlm';
        File(visionNpu).writeAsBytesSync(
          eg2Container(vision: true, audio: true, visionConstraint: 'npu'),
        );
        expect(readLiteRtLmMediaTowers(audioNpu).audioOnNpuOnly, isTrue);
        expect(readLiteRtLmMediaTowers(visionNpu).audioOnNpuOnly, isFalse);
      });

      test('an unreadable container on the GPU is a load failure naming the '
          'towers it looked for', () async {
        hostIs(_LinuxX64());
        File('$bundles/garbage.litertlm').writeAsBytesSync(List.filled(64, 1));
        await expectLater(
          describeGpu(model: 'garbage.litertlm'),
          throwsA(isA<EmbeddingLoadException>()),
        );
        expect(
          () => readLiteRtLmMediaTowersForCore('$bundles/garbage.litertlm'),
          throwsA(
            isA<EmbeddingLoadException>().having(
              (e) => e.message,
              'message',
              contains('its vision and audio towers'),
            ),
          ),
        );
      });

      test(
        'a per-SoC bundle with gpu is still refused: it runs on its NPU',
        () async {
          hostIs(_IntelWindows());
          await expectLater(
            describeGpu(model: 'eg2_ptl.litertlm'),
            throwsA(isA<EmbeddingLoadException>()),
          );
        },
      );

      test(
        'requireWeightCache on the GPU applies (the pass checks ML Drift\'s '
        'caches): no not-applied notice, and the flag reaches the pass',
        () async {
          hostIs(_LinuxX64());
          resetRequireWeightCacheNotice();
          final logged = <String>[];
          final original = debugPrint;
          debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
          addTearDown(() {
            debugPrint = original;
            resetRequireWeightCacheNotice();
          });
          const strict = LiteRtEmbeddingBackend(requireWeightCache: true);
          final d = await describeGpu(b: strict);
          final config = d.config as LiteRtLmEmbeddingConfig;
          expect(config.gpu, isTrue);
          expect(config.requireWeightCache, isTrue);
          expect(
            logged.where((line) => line.contains('requireWeightCache')),
            isEmpty,
          );
        },
      );
    },
  );
}

/// A Linux x64 desktop: no NPU vendor runs there, so nothing may be asked.
final class _LinuxX64 implements LiteRtLmNpuHost {
  @override
  String get operatingSystem => 'linux';
  @override
  String get abi => 'linux_x64';
  @override
  Future<NpuStackCheck> stack(NpuStack vendor) async =>
      throw StateError('linux_x64 has no NPU stack to ask about');
  @override
  String? unreachable(NpuStack vendor) =>
      throw StateError('linux_x64 has no NPU to probe');
  @override
  Future<String> prepareDispatchDir(NpuStack vendor) async =>
      throw StateError('linux_x64 has no NPU dispatch');
}

/// Counts every time an engine asks for a tokenizer.
/// macOS on Apple silicon: an EmbeddingGemma 2 GPU host since
/// native-v0.19.0-a, with no NPU vendor.
/// An Apple-silicon Mac whose build carries the Apple Core AI dispatch.
final class _CoreAiMac implements LiteRtLmNpuHost {
  @override
  String get operatingSystem => 'macos';
  @override
  String get abi => 'macos_arm64';
  @override
  Future<NpuStackCheck> stack(NpuStack vendor) async => switch (vendor) {
    NpuStack.appleCoreAi => const NpuStackCheck.bundled(),
    _ => throw StateError('a Mac has no ${vendor.label} stack to ask about'),
  };
  @override
  String? unreachable(NpuStack vendor) => null;
  @override
  Future<String> prepareDispatchDir(NpuStack vendor) async => '/Apps/demo';
}

final class _AppleMac implements LiteRtLmNpuHost {
  @override
  String get operatingSystem => 'macos';
  @override
  String get abi => 'macos_arm64';
  @override
  Future<NpuStackCheck> stack(NpuStack vendor) async =>
      throw StateError('macos_arm64 has no NPU stack to ask about');
  @override
  String? unreachable(NpuStack vendor) =>
      throw StateError('macos_arm64 has no NPU to probe');
  @override
  Future<String> prepareDispatchDir(NpuStack vendor) async =>
      throw StateError('macos_arm64 has no NPU dispatch');
}

final class _CountingTokenizers implements EmbeddingTokenizerProvider {
  int asked = 0;

  @override
  String get name => 'counting';

  @override
  int get priority => 0;

  @override
  bool canHandle(EmbeddingModelSpec spec) {
    asked++;
    return true;
  }

  @override
  EmbeddingTokenizerFactory get factory => _tokenize;
}

Future<EmbeddingTokenizer> _tokenize(String _) =>
    throw UnimplementedError('describe() tests never tokenize');

/// A Qualcomm Android phone whose app bundled the NPU stack.
final class _QualcommAndroid implements LiteRtLmNpuHost {
  bool prepared = false;
  @override
  String get operatingSystem => 'android';
  @override
  String get abi => 'android_arm64';
  @override
  Future<NpuStackCheck> stack(NpuStack vendor) async => switch (vendor) {
    NpuStack.qualcomm => const NpuStackCheck.bundled(),
    NpuStack.googleTensor || NpuStack.mediatek => throw StateError(
      'this fake is specifically a Qualcomm Android phone',
    ),
    NpuStack.intel => throw StateError(
      'an Android host has no Intel stack to ask about',
    ),
    NpuStack.appleCoreAi || NpuStack.nvidiaTensorRtRtx => throw StateError(
      'an Android host has no ${vendor.label} stack to ask about',
    ),
  };
  @override
  String? unreachable(NpuStack vendor) => null;
  @override
  Future<String> prepareDispatchDir(NpuStack vendor) async {
    prepared = true;
    return '/data/app/npu';
  }
}

/// A Windows x64 PC: its build carries the Intel stack beside the executable.
final class _IntelWindows implements LiteRtLmNpuHost {
  @override
  String get operatingSystem => 'windows';
  @override
  String get abi => 'windows_x64';
  @override
  Future<NpuStackCheck> stack(NpuStack vendor) async => switch (vendor) {
    NpuStack.intel => const NpuStackCheck.bundled(),
    NpuStack.qualcomm => throw StateError(
      'a Windows host has no Qualcomm stack to ask about',
    ),
    NpuStack.googleTensor => throw StateError(
      'a Windows host has no Google Tensor stack to ask about',
    ),
    NpuStack.mediatek => throw StateError(
      'a Windows host has no MediaTek stack to ask about',
    ),
    NpuStack.appleCoreAi || NpuStack.nvidiaTensorRtRtx => throw StateError(
      'this fake is specifically an Intel Windows PC',
    ),
  };
  @override
  String? unreachable(NpuStack vendor) =>
      vendor == NpuStack.intel ? null : 'not this host';
  @override
  Future<String> prepareDispatchDir(NpuStack vendor) async => r'C:\Apps\demo';
}
