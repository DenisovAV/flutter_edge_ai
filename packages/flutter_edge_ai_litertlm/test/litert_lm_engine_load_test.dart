// LiteRtLmEngine.createModel on the VM: a synthetic .litertlm on disk, the
// real bundle reader and load plan, and a fake LiteRtLmEngineHost in place of
// path_provider, the NPU probes and the FFI client. It guards the wiring
// between them, which only a device run reached before: the plan's backends
// and encoders reaching the client and the model, the bundle read's error
// mapping, the app's NPU stack asked before any NPU probe, and the message of
// a failed NPU create.

import 'dart:async';
import 'dart:math' show max;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/ffi_inference_model.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;
import 'package:flutter_edge_ai_litertlm/src/adapter/tool_calls.dart'
    show liteRtLmToolCallsOf;
import 'package:flutter_edge_ai_litertlm/src/litert_lm_engine_host.dart';
import 'package:litertlm_dart/internal.dart' show NpuStack;
import 'package:flutter_test/flutter_test.dart';

import 'litertlm_container_fixture.dart';

typedef _Attempt = ({
  String backend,
  String visionBackend,
  String audioBackend,
});

class _FakeHost extends EngineHost implements LiteRtLmNpuHost {
  _FakeHost({
    this.os = 'macos',
    this.abiName = 'macos_arm64',
    NpuStackCheck stack = const NpuStackCheck.bundled(),
    this.stacks = const {},
    this.npuShips = false,
    this.failures = const {},
  }) : stackCheck = stack;

  final String os;
  final String abiName;
  final NpuStackCheck stackCheck;
  final Map<NpuStack, NpuStackCheck> stacks;
  final bool npuShips;

  /// The error each backend's create throws; a backend not here succeeds.
  final Map<String, Exception> failures;

  final attempts = <_Attempt>[];
  int stackChecks = 0;
  int npuProbes = 0;

  /// Every vendor whose stack or device was asked about, in order.
  final askedVendors = <NpuStack>[];

  /// The vendor whose dispatch directory each NPU attempt prepared.
  final preparedFor = <NpuStack>[];

  /// The NPU dispatch handed to each attempt, in order (null for gpu/cpu).
  final npuDispatches = <NpuDispatch?>[];
  final nativeLogLevels = <LiteRtLmLogLevel?>[];

  /// The activation type (wire value) handed to each attempt.
  final activationDataTypes = <int?>[];
  final gpuActivationReasons = <GpuActivationReason?>[];

  /// The library each create went to.
  final libraries = <LiteRtLmLibrary>[];

  /// The context (`maxTokens`) each create was given.
  final contexts = <int?>[];

  /// Creates running at this moment, and the most there ever were.
  int creating = 0;
  int mostCreatingAtOnce = 0;

  Future<String> cacheDir() async => Directory.systemTemp.path;

  @override
  LiteRtLmNpuHost npuHost(NpuPlatform? platform) => this;

  /// Each `(modelPath, cacheDir)` NVIDIA's cache locations were set for.
  final nvidiaCaches = <(String, String?)>[];

  @override
  void setNvidiaCacheLocations({
    required String modelPath,
    required String? cacheDir,
  }) => nvidiaCaches.add((modelPath, cacheDir));

  /// The adapter's view of this host.
  late final LiteRtLmEngineHost adapter = _AdapterHost(this);

  /// Runs once the engine is created.
  void Function()? onCreated;

  /// What the device's GPU family probe answers.
  AndroidGpuFamily? gpuFamily;

  @override
  AndroidGpuFamily? androidGpuFamily() => gpuFamily;

  @override
  String get operatingSystem => os;

  @override
  String get abi => abiName;

  @override
  Future<NpuStackCheck> stack(NpuStack vendor) async {
    stackChecks++;
    askedVendors.add(vendor);
    return stacks[vendor] ?? stackCheck;
  }

  @override
  String? unreachable(NpuStack vendor) {
    npuProbes++;
    askedVendors.add(vendor);
    return npuShips ? null : 'the fake host has no NPU';
  }

  @override
  Future<String> prepareDispatchDir(NpuStack vendor) async {
    preparedFor.add(vendor);
    return '/fake/npu/${vendor.name}';
  }

  @override
  Future<void> initializeClient(
    LiteRtLmFfiClient client, {
    required String modelPath,
    required String backend,
    required int? maxTokens,
    int? contextWindow,
    required String? cacheDir,
    required bool enableVision,
    required String visionBackend,
    required int maxNumImages,
    required bool enableAudio,
    required String audioBackend,
    required bool? enableSpeculativeDecoding,
    required int? speculativeDecodingMode,
    double? speculativeDecodingLenience,
    List<String>? selectedSignatures,
    int? loraRank,
    int? audioLoraRank,
    required int? numThreads,
    required int? activationDataType,
    required GpuActivationReason? gpuActivationReason,
    required NpuDispatch? npuDispatch,
    required LiteRtLmLogLevel? nativeLogLevel,
    BenchmarkTokens? benchmarkTokens,
    int? maxVisionTokensPerImage,
    LiteRtLmLibrary library = LiteRtLmLibrary.own,
  }) async {
    libraries.add(library);
    contexts.add(maxTokens);
    client.libraryForTest = library;
    gpuActivationReasons.add(gpuActivationReason);
    nativeLogLevels.add(nativeLogLevel);
    activationDataTypes.add(activationDataType);
    mostCreatingAtOnce = max(mostCreatingAtOnce, ++creating);
    // A create takes time; another one started meanwhile would overlap it.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    creating--;
    attempts.add((
      backend: backend,
      visionBackend: visionBackend,
      audioBackend: audioBackend,
    ));
    npuDispatches.add(npuDispatch);
    if (failures[backend] case final error?) throw error;
    onCreated?.call();
  }
}

/// The adapter's host over a [_FakeHost]: its ABI, cache directory and GPU
/// family.
class _AdapterHost extends LiteRtLmEngineHost {
  _AdapterHost(this.fake);

  final _FakeHost fake;

  @override
  Future<String> cacheDir() => fake.cacheDir();

  @override
  String get abi => fake.abi;

  @override
  AndroidGpuFamily? androidGpuFamily() => fake.androidGpuFamily();

  @override
  LiteRtLmNpuHost npuHost() => fake;
}

/// Puts [host] under both the adapter's load and litertlm_dart's.
void _install(_FakeHost? host) {
  debugLiteRtLmEngineHost = host?.adapter;
  debugEngineHost = host;
}

/// Records what [LiteRtLmFfiClient.initialize] is given; creates no engine.
class _InitCapturingClient extends LiteRtLmFfiClient {
  LiteRtLmLogLevel? nativeLogLevel;
  GpuActivationReason? gpuActivationReason;
  int? budget;

  @override
  Future<void> initialize({
    required String modelPath,
    String backend = 'gpu',
    int? maxTokens = 2048,
    int? contextWindow,
    String? cacheDir,
    bool enableVision = false,
    String visionBackend = 'cpu',
    int maxNumImages = 0,
    bool enableAudio = false,
    String audioBackend = 'cpu',
    bool? enableSpeculativeDecoding,
    int? speculativeDecodingMode,
    double? speculativeDecodingLenience,
    List<String>? selectedSignatures,
    int? loraRank,
    int? audioLoraRank,
    int? numThreads,
    int? activationDataType,
    GpuActivationReason? gpuActivationReason,
    NpuDispatch? npuDispatch,
    LiteRtLmLogLevel? nativeLogLevel,
    int? thinkingTokenBudget,
    BenchmarkTokens? benchmarkTokens,
    int? maxVisionTokensPerImage,
    LiteRtLmLibrary library = LiteRtLmLibrary.own,
  }) async {
    this.gpuActivationReason = gpuActivationReason;
    this.nativeLogLevel = nativeLogLevel;
    budget = thinkingTokenBudget;
  }
}

/// A Gemma 4-shaped container: the text model, optionally the two encoders
/// and a `tf_lite_aux` section, each with the `backend_constraint` given; the
/// text model and the vision encoder stamped for an NPU when asked.
Uint8List _bundle({
  String? text,
  (String, String)? textStamp,
  String? vision,
  (String, String)? visionStamp,
  String? audio,
  bool encoders = true,
  bool aux = false,
  (String, String)? auxStamp,
  int? llmModelType,
}) => litertlmContainer(
  [
    (
      type: sectionTfliteModel,
      modelType: 'tf_lite_prefill_decode',
      bytes: tfliteModel({
        if (textStamp != null)
          'LiteRtStamp': liteRtStamp(textStamp.$1, textStamp.$2),
      }),
    ),
    if (encoders) ...[
      (
        type: sectionTfliteModel,
        modelType: 'tf_lite_vision_encoder',
        bytes: tfliteModel({
          if (visionStamp != null)
            'LiteRtStamp': liteRtStamp(visionStamp.$1, visionStamp.$2),
        }),
      ),
      (
        type: sectionTfliteModel,
        modelType: 'tf_lite_audio_encoder_hw',
        bytes: tfliteModel({}),
      ),
    ],
    // An `LlmMetadata` naming the family: `llm_model_type` (6) holding the
    // oneof case [llmModelType] (gemma4 = 8, function_gemma = 3).
    if (llmModelType != null)
      (type: 5, modelType: null, bytes: [0x32, 2, (llmModelType << 3) | 2, 0]),
    if (aux || auxStamp != null)
      (
        type: sectionTfliteModel,
        modelType: 'tf_lite_aux',
        bytes: tfliteModel({
          if (auxStamp != null)
            'LiteRtStamp': liteRtStamp(auxStamp.$1, auxStamp.$2),
        }),
      ),
  ],
  items: {
    0: {'backend_constraint': ?text},
    if (encoders) ...{
      1: {'backend_constraint': ?vision},
      2: {'backend_constraint': ?audio},
    },
  },
);

void main() {
  late Directory root;
  late _FakeHost host;

  setUp(() {
    root = Directory.systemTemp.createTempSync('engine_load_');
    host = _FakeHost();
    _install(host);
  });

  tearDown(() {
    _install(null);
    debugIntelBrokenNpuMaskAux = null;
    root.deleteSync(recursive: true);
  });

  String write(String name, List<int> bytes) =>
      (File('${root.path}/$name')..writeAsBytesSync(bytes)).path;

  // A file the bundle reader cannot read (a `.task` zip): the rules that need
  // no file apply, the NPU among them. A generic `.litertlm` that was read is
  // never tried on the NPU (it has no NPU graph).
  String writeUnread(String name) =>
      write(name, [0x50, 0x4b, 3, 4, ...List.filled(60, 0)]);

  Future<InferenceModel> load(
    String path, {
    PreferredBackend? preferredBackend,
    bool supportImage = false,
    bool supportAudio = false,
    bool backendFallback = true,
    LiteRtLmLogLevel? nativeLogLevel,
    int? thinkingTokenBudget,
    ModelType modelType = ModelType.gemmaIt,
    int maxTokens = 1024,
    ActivationDataType? activationDataType,
  }) =>
      LiteRtLmEngine(
        backendFallback: backendFallback,
        nativeLogLevel: nativeLogLevel,
        thinkingTokenBudget: thinkingTokenBudget,
      ).createModel(
        InferenceModelSpec(
          name: 'test',
          modelSource: FileSource(path),
          modelType: modelType,
          fileType: ModelFileType.litertlm,
        ),
        RuntimeConfig(
          maxTokens: maxTokens,
          modelPath: path,
          activationDataType: activationDataType,
          preferredBackend: preferredBackend,
          supportImage: supportImage,
          supportAudio: supportAudio,
        ),
      );

  Future<List<String>> printedBy(Future<void> Function() body) async {
    final printed = <String>[];
    await runZoned(
      body,
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
    return printed;
  }

  /// The release-visible warnings among [printed]: a debug-only notice, such
  /// as an unreadable file's, is not one.
  List<String> warnings(List<String> printed) => [
    for (final line in printed)
      if (line.startsWith('[flutter_edge_ai] WARNING')) line,
  ];

  test('LiteRtLmEngine keeps several models open (MultiModelEngine)', () {
    expect(const LiteRtLmEngine(), isA<MultiModelEngine>());
  });

  test('engine creates run one at a time, on every backend', () async {
    final path = write('gpu.litertlm', _bundle(text: 'gpu,cpu'));
    final models = await Future.wait([
      load(path, preferredBackend: PreferredBackend.gpu),
      load(path, preferredBackend: PreferredBackend.cpu),
      load(path, preferredBackend: PreferredBackend.gpu),
    ]);
    expect(host.attempts, hasLength(3));
    expect(host.mostCreatingAtOnce, 1);
    for (final model in models) {
      await model.close();
    }
  });

  test(
    "the model's conversations replay tool calls with core's parser",
    () async {
      host = _FakeHost(abiName: 'ios_arm64');
      _install(host);
      final path = write('m.litertlm', _bundle(text: 'gpu,cpu'));
      final model =
          await load(path, preferredBackend: PreferredBackend.cpu)
              as FfiInferenceModel;
      final conversation = await model.engine.createConversation();
      expect(
        (conversationHandle(conversation) as VirtualConversationHandle)
            .toolCallsOf,
        same(liteRtLmToolCallsOf),
      );
      await conversation.close();
      await model.close();
    },
  );

  test('nativeLogLevel reaches every attempt; unset stays null', () async {
    final path = write('gpu.litertlm', _bundle(text: 'gpu,cpu'));
    final quiet = await load(path, nativeLogLevel: LiteRtLmLogLevel.silent);
    final plain = await load(path);
    expect(host.nativeLogLevels, [LiteRtLmLogLevel.silent, null]);
    await quiet.close();
    await plain.close();
  });

  test('video: a Qwen4 bundle loaded with images takes it, nothing else '
      'does', () async {
    Future<bool> takesVideo(int? type, {required bool supportImage}) async {
      final path = write('m$type.litertlm', _bundle(llmModelType: type));
      final model =
          await load(path, supportImage: supportImage) as FfiInferenceModel;
      await model.close();
      return model.supportVideo;
    }

    expect(await takesVideo(14, supportImage: true), isTrue);
    expect(await takesVideo(14, supportImage: false), isFalse);
    expect(await takesVideo(8, supportImage: true), isFalse);
    expect(await takesVideo(null, supportImage: true), isFalse);
  });

  test('video is off, and the model loads, when its type cannot be '
      'read', () async {
    final bytes = _bundle(llmModelType: 14);
    final path = write('gone.litertlm', bytes);
    host.onCreated = () => File(path).deleteSync();
    final model = await load(path, supportImage: true) as FfiInferenceModel;
    expect(model.supportVideo, isFalse);
    await model.close();
  });

  test('thinkingTokenBudget reaches the model whatever backend loaded, a '
      'fallback included; unset stays null', () async {
    final path = write('gpu.litertlm', _bundle(text: 'gpu,cpu'));
    host = _FakeHost(
      failures: const {'gpu': LiteRtLmEngineCreateException('no GPU')},
    );
    _install(host);
    final budgeted = await load(path, thinkingTokenBudget: 2048);
    final plain = await load(path);
    expect(host.attempts.map((a) => a.backend), ['gpu', 'cpu', 'gpu', 'cpu']);
    // The budget goes with every send that thinks (per send, not per engine).
    expect((budgeted as FfiInferenceModel).thinkingTokenBudget, 2048);
    expect((plain as FfiInferenceModel).thinkingTokenBudget, isNull);
    await budgeted.close();
    await plain.close();
  });

  test('a GPU_ARTISAN bundle loads through Google\'s library on the GPU '
      'only, without the Gemma 4 float32 rule, and refuses ToolChoice.required '
      'by name', () async {
    final path = write(
      'a-gpu.litertlm',
      litertlmContainer([
        (
          type: sectionTfliteModel,
          modelType: 'tf_lite_artisan_text_decoder',
          bytes: tfliteModel({}),
        ),
        // LlmMetadata naming Gemma 4 (llm_model_type case 8).
        (type: 5, modelType: null, bytes: [0x32, 2, (8 << 3) | 2, 0]),
      ]),
    );
    final model =
        await load(path, modelType: ModelType.gemma4, maxTokens: 4096)
            as FfiInferenceModel;
    expect(host.attempts.map((a) => a.backend), ['gpu']);
    expect(host.libraries, [LiteRtLmLibrary.gpuArtisan]);
    expect(host.activationDataTypes, [null]);
    expect(host.gpuActivationReasons, [null]);
    expect(model.activeBackend, PreferredBackend.gpu);
    expect(model.toolChoiceRefusal, gpuArtisanToolChoiceRefusal);
    // Google's library fails a turn sent with a repetition penalty.
    expect(model.supportsRepetitionPenalty, isFalse);
    await expectLater(
      model.openChat(repetitionPenalty: 1.5),
      throwsUnsupportedError,
    );
    // Its turn ends are guessed: no structured output, no option scoring.
    expect(model.structuredOutput.isSupported, isFalse);
    expect(model.structuredOutput.reason, contains('GPU_ARTISAN'));
    await expectLater(
      // ignore: invalid_use_of_protected_member, experimental_member_use
      model.openOptionScorer(),
      // ignore: experimental_member_use
      throwsA(isA<DeciderUnsupportedException>()),
    );
    await model.close();

    for (final backend in [PreferredBackend.cpu, PreferredBackend.npu]) {
      await expectLater(
        load(path, preferredBackend: backend, backendFallback: false),
        throwsA(
          predicate((e) => '$e'.contains('GPU_ARTISAN build'), 'names it'),
        ),
      );
    }
    expect(host.attempts, hasLength(1), reason: 'refused before any engine');
  });

  test('a bundle whose family LiteRT-LM applies no tool choice for refuses '
      'it by the model, so a session says so when it opens', () async {
    final unnamed =
        await load(
              write('unnamed-tools.litertlm', _bundle(text: 'cpu')),
              preferredBackend: PreferredBackend.cpu,
            )
            as FfiInferenceModel;
    expect(unnamed.toolChoiceRefusal, isNotNull);
    await unnamed.close();

    final gemma4 =
        await load(
              write('g4-tools.litertlm', _bundle(text: 'cpu', llmModelType: 8)),
              preferredBackend: PreferredBackend.cpu,
            )
            as FfiInferenceModel;
    expect(gemma4.toolChoiceRefusal, isNull);
    await gemma4.close();
  });

  test('Gemma 4: maxTokens reaches the activation default, and only the GPU '
      'attempt takes it (LiteRT-LM #4001)', () async {
    // The bundle names its family; the runtime's rule decides from it.
    final path = write(
      'g4.litertlm',
      _bundle(text: 'gpu,cpu', llmModelType: 8),
    );
    final unnamed = write('unnamed.litertlm', _bundle(text: 'gpu,cpu'));
    host = _FakeHost(
      failures: const {'gpu': LiteRtLmEngineCreateException('no GPU')},
    );
    _install(host);
    final long = await load(path, modelType: ModelType.gemma4, maxTokens: 4096);
    final short = await load(
      path,
      modelType: ModelType.gemma4,
      maxTokens: 2048,
    );
    final pinned = await load(
      path,
      modelType: ModelType.gemma4,
      maxTokens: 4096,
      activationDataType: ActivationDataType.float16,
    );
    // A bundle that names no family is judged by the type the app declared.
    final otherFamily = await load(unnamed, maxTokens: 4096);
    final onCpu = await load(
      path,
      modelType: ModelType.gemma4,
      maxTokens: 4096,
      preferredBackend: PreferredBackend.cpu,
    );
    expect(host.attempts.map((a) => a.backend), [
      ...['gpu', 'cpu'],
      ...['gpu', 'cpu'],
      ...['gpu', 'cpu'],
      ...['gpu', 'cpu'],
      'cpu',
    ]);
    // float32 = 0, float16 = 1 (`activationDataTypeWireValue`).
    expect(host.activationDataTypes, [
      ...[0, null],
      ...[null, null],
      ...[1, 1],
      ...[null, null],
      null,
    ]);
    // Why, for a failed create's message: only the GPU attempt that took the
    // engine's float32 carries a reason; a caller's float16 carries none.
    expect(host.gpuActivationReasons, [
      ...[GpuActivationReason.gemma4LongContext, null],
      ...[null, null],
      ...[null, null],
      ...[null, null],
      null,
    ]);
    for (final model in [long, short, pinned, otherFamily, onCpu]) {
      await model.close();
    }
  });

  test('a CPU-only FunctionGemma load reads no activation header and warns '
      'about no GPU attempt; a GPU load of an unreadable one does', () async {
    // Not a .litertlm container: the activation header cannot be read.
    final path = write('fg.litertlm', Uint8List.fromList(List.filled(64, 7)));
    host = _FakeHost();
    _install(host);
    Future<List<String>> printed(Future<void> Function() body) async {
      final lines = <String>[];
      await runZoned(
        body,
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => lines.add(line),
        ),
      );
      return lines;
    }

    bool warns(List<String> lines) =>
        lines.any((l) => l.contains('could not read which activation type'));
    final cpu = await printed(() async {
      final m = await load(
        path,
        modelType: ModelType.functionGemma,
        preferredBackend: PreferredBackend.cpu,
      );
      await m.close();
    });
    expect(warns(cpu), isFalse, reason: '$cpu');
    final gpu = await printed(() async {
      final m = await load(
        path,
        modelType: ModelType.functionGemma,
        preferredBackend: PreferredBackend.gpu,
      );
      await m.close();
    });
    expect(warns(gpu), isTrue, reason: '$gpu');
  });

  test('the GPU activation follows the model type the app declared, not the '
      "bundle's: a Gemma 4 bundle declared gemmaIt stays at the GPU default "
      'above 2,048 tokens', () async {
    final path = write(
      'g4.litertlm',
      _bundle(text: 'gpu,cpu', llmModelType: 8),
    );
    host = _FakeHost(
      failures: const {'gpu': LiteRtLmEngineCreateException('no GPU')},
    );
    _install(host);
    final model = await load(
      path,
      modelType: ModelType.gemmaIt,
      maxTokens: 4096,
    );
    expect(host.activationDataTypes.first, isNull);
    await model.close();
  });

  test('a Gemma 4 bundle that names no family keeps the rule by the type the '
      'app declared', () async {
    final path = write('unnamed_g4.litertlm', _bundle(text: 'gpu,cpu'));
    host = _FakeHost(
      failures: const {'gpu': LiteRtLmEngineCreateException('no GPU')},
    );
    _install(host);
    final model = await load(
      path,
      modelType: ModelType.gemma4,
      maxTokens: 4096,
    );
    expect(host.attempts.map((a) => a.backend), ['gpu', 'cpu']);
    expect(host.activationDataTypes, [0, null]);
    await model.close();
  });

  test(
    'on an Android GPU, a declared gemma4 above 2,048 tokens runs '
    'float32 as elsewhere, with no warning; float16 asked for is honoured',
    () async {
      final path = write('g4.litertlm', _bundle(text: 'gpu,cpu'));
      host = _FakeHost(os: 'android', abiName: 'android_arm64');
      _install(host);
      final printed = <String>[];
      final models = await runZoned(
        () async => [
          await load(
            path,
            modelType: ModelType.gemma4,
            maxTokens: 4096,
            preferredBackend: PreferredBackend.gpu,
          ),
          await load(
            path,
            modelType: ModelType.gemma4,
            maxTokens: 8192,
            preferredBackend: PreferredBackend.gpu,
          ),
          await load(
            path,
            modelType: ModelType.gemma4,
            maxTokens: 4096,
            preferredBackend: PreferredBackend.gpu,
            activationDataType: ActivationDataType.float16,
          ),
        ],
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      // Wire values: 0 = float32, 1 = float16.
      expect(host.activationDataTypes, [0, 0, 1]);
      expect(host.gpuActivationReasons, [
        GpuActivationReason.gemma4LongContext,
        GpuActivationReason.gemma4LongContext,
        null,
      ]);
      expect(printed.where((l) => l.contains('WARNING')), isEmpty);
      for (final model in models) {
        await model.close();
      }
    },
  );

  test('the real host hands the client the activation reason and the log '
      'level', () async {
    final client = _InitCapturingClient();
    await const EngineHost().initializeClient(
      client,
      modelPath: 'm',
      backend: 'cpu',
      maxTokens: 1024,
      cacheDir: 'c',
      enableVision: false,
      visionBackend: 'cpu',
      maxNumImages: 0,
      enableAudio: false,
      audioBackend: 'cpu',
      enableSpeculativeDecoding: null,
      speculativeDecodingMode: null,
      numThreads: null,
      activationDataType: 0,
      gpuActivationReason: GpuActivationReason.functionGemmaWithoutKey,
      npuDispatch: null,
      nativeLogLevel: LiteRtLmLogLevel.silent,
    );
    expect(
      client.gpuActivationReason,
      GpuActivationReason.functionGemmaWithoutKey,
    );
    expect(client.nativeLogLevel, LiteRtLmLogLevel.silent);
    expect(client.budget, isNull, reason: 'the budget goes with each send');
  });

  test('a thinkingTokenBudget LiteRT-LM cannot take is refused before any '
      'engine', () async {
    final path = write('gpu.litertlm', _bundle(text: 'gpu,cpu'));
    // Above 0x7fffffff the C int would wrap: 1 << 32 would arrive as 0.
    for (final budget in [0, -1, 0x80000000, 1 << 32]) {
      await expectLater(
        load(path, thinkingTokenBudget: budget),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.name,
            'name',
            'thinkingTokenBudget',
          ),
        ),
      );
    }
    expect(host.attempts, isEmpty);
  });

  test(
    "the plan's text backends are the ones the client is asked for",
    () async {
      final model = await load(write('cpu.litertlm', _bundle(text: 'cpu')));

      expect(host.attempts.map((a) => a.backend), ['cpu']);
      expect(model.activeBackend, PreferredBackend.cpu);
      await model.close();
    },
  );

  test(
    'an NPU attempt gets the dispatch of the vendor its bundle is stamped '
    'for, and an unreadable file that of the vendor this host reaches',
    () async {
      host = _FakeHost(os: 'android', abiName: 'android_arm64', npuShips: true);
      _install(host);
      final stamped = await load(
        write('sm8750.litertlm', _bundle(textStamp: ('Qualcomm', 'SM8750'))),
      );
      expect(host.attempts.map((a) => a.backend), ['npu']);
      expect(host.askedVendors, [NpuStack.qualcomm, NpuStack.qualcomm]);
      expect(host.preparedFor, [NpuStack.qualcomm]);
      expect(host.npuDispatches.single, (
        dir: '/fake/npu/qualcomm',
        useHwMasking: true,
        stagesWeightBanks: false,
        executorFlags: npuExecutorFlags,
      ));
      await stamped.close();

      host = _FakeHost(os: 'android', abiName: 'android_arm64', npuShips: true);
      _install(host);
      final unread = await load(
        writeUnread('unread.task'),
        preferredBackend: PreferredBackend.npu,
      );
      expect(host.attempts.map((a) => a.backend), ['npu']);
      expect(host.preparedFor, [NpuStack.qualcomm]);
      await unread.close();
    },
  );

  test(
    'Tensor G5/G6 bundles expose only Google dispatch and never fall back',
    () async {
      for (final soc in ['Tensor_G5', 'Tensor_G6']) {
        host = _FakeHost(
          os: 'android',
          abiName: 'android_arm64',
          npuShips: true,
          failures: const {
            'npu': LiteRtLmEngineCreateException('Google NPU create failed'),
          },
        );
        _install(host);

        await expectLater(
          load(write('$soc.litertlm', _bundle(textStamp: ('Google', soc)))),
          throwsA(
            isA<BackendInitException>().having(
              (e) => e.attempts.length,
              'attempts',
              1,
            ),
          ),
        );
        expect(host.attempts.map((a) => a.backend), ['npu'], reason: soc);
        expect(host.askedVendors, [
          NpuStack.googleTensor,
          NpuStack.googleTensor,
        ], reason: soc);
        expect(host.preparedFor, [NpuStack.googleTensor], reason: soc);
        expect(host.npuDispatches.single, (
          dir: '/fake/npu/googleTensor',
          useHwMasking: true,
          stagesWeightBanks: false,
          executorFlags: npuExecutorFlags,
        ));
      }
    },
  );

  test(
    'a MediaTek bundle exposes only the MediaTek dispatch and never falls back',
    () async {
      host = _FakeHost(
        os: 'android',
        abiName: 'android_arm64',
        npuShips: true,
        failures: const {
          'npu': LiteRtLmEngineCreateException('MediaTek NPU create failed'),
        },
      );
      _install(host);

      await expectLater(
        load(
          write('mt6991.litertlm', _bundle(textStamp: ('MediaTek', 'mt6991'))),
        ),
        throwsA(
          isA<BackendInitException>().having(
            (e) => e.attempts.length,
            'attempts',
            1,
          ),
        ),
      );
      expect(host.attempts.map((a) => a.backend), ['npu']);
      expect(host.askedVendors, [NpuStack.mediatek, NpuStack.mediatek]);
      expect(host.preparedFor, [NpuStack.mediatek]);
      expect(host.npuDispatches.single, (
        dir: '/fake/npu/mediatek',
        useHwMasking: true,
        stagesWeightBanks: false,
        executorFlags: npuExecutorFlags,
      ));
    },
  );

  test('Windows x64: the HW mask update path is turned on only for a bundle '
      'whose PTL-stamped tf_lite_aux is listed by length and sha256; another '
      'PTL aux, one whose masks run on the CPU, and a Lunar Lake bundle keep '
      'it off', () async {
    const ptl = ('IntelOpenVINO', 'PTL');
    const lnl = ('IntelOpenVINO', 'LNL');
    // The aux section the container fixture writes for a PTL stamp.
    final ptlAux = tfliteModel({'LiteRtStamp': liteRtStamp(ptl.$1, ptl.$2)});
    final listed = [
      (
        length: ptlAux.length,
        sha256: sha256.convert(ptlAux).toString(),
        file: 'ptl_npu_aux.litertlm',
        issue: 'its masks are wrong past ~2,048 tokens',
      ),
    ];
    final sameLengthOtherHash = [
      (
        length: ptlAux.length,
        sha256: '0' * 64,
        file: 'ptl_npu_aux.litertlm',
        issue: 'its masks are wrong past ~2,048 tokens',
      ),
    ];
    for (final (name, bytes, broken, expected) in [
      (
        'ptl_npu_aux.litertlm',
        _bundle(textStamp: ptl, auxStamp: ptl, encoders: false),
        listed,
        true,
      ),
      (
        'ptl_npu_aux_other_hash.litertlm',
        _bundle(textStamp: ptl, auxStamp: ptl, encoders: false),
        sameLengthOtherHash,
        false,
      ),
      (
        'ptl_npu_aux_shipped_list.litertlm',
        _bundle(textStamp: ptl, auxStamp: ptl, encoders: false),
        null,
        false,
      ),
      (
        'ptl_cpu_aux.litertlm',
        _bundle(textStamp: ptl, aux: true, encoders: false),
        listed,
        false,
      ),
      (
        'lnl.litertlm',
        _bundle(textStamp: lnl, auxStamp: lnl, encoders: false),
        listed,
        false,
      ),
    ]) {
      host = _FakeHost(os: 'windows', abiName: 'windows_x64', npuShips: true);
      _install(host);
      debugIntelBrokenNpuMaskAux = broken;
      late InferenceModel model;
      final printed = await printedBy(() async {
        model = await load(write(name, bytes));
      });
      expect(host.attempts.map((a) => a.backend), ['npu'], reason: name);
      expect(host.npuDispatches.single, (
        dir: '/fake/npu/intel',
        useHwMasking: expected,
        stagesWeightBanks: true,
        executorFlags: npuExecutorFlags,
      ), reason: name);
      expect(
        printed.any((line) => line.contains('wrong past ~2,048 tokens')),
        expected,
        reason: "$name: the log names the file's known issue",
      );
      await model.close();
    }
  });

  test('Windows x64: the Intel stack is checked before the NPU is tried, and '
      'an Intel attempt turns the HW mask update path off and claims its '
      'weight banks', () async {
    host = _FakeHost(os: 'windows', abiName: 'windows_x64', npuShips: true);
    _install(host);
    final path = writeUnread('unread.task');
    final model = await load(path, preferredBackend: PreferredBackend.npu);
    expect(host.attempts.map((a) => a.backend), ['npu']);
    expect(host.askedVendors, [NpuStack.intel, NpuStack.intel]);
    expect(host.npuDispatches.single, (
      dir: '/fake/npu/intel',
      useHwMasking: false,
      stagesWeightBanks: true,
      executorFlags: npuExecutorFlags,
    ));
    await model.close();

    const missing = r'LiteRtDispatch.dll is not beside the executable (C:\app)';
    const nvidiaMissing =
        'this app was built without the NVIDIA TensorRT-RTX stack';
    host = _FakeHost(
      os: 'windows',
      abiName: 'windows_x64',
      npuShips: true,
      stack: const NpuStackCheck.missing(missing),
      stacks: const {
        NpuStack.nvidiaTensorRtRtx: NpuStackCheck.missing(nvidiaMissing),
      },
    );
    _install(host);
    late InferenceModel fallback;
    final printed = await printedBy(() async {
      fallback = await load(path, preferredBackend: PreferredBackend.npu);
    });
    expect(host.attempts.map((a) => a.backend), ['gpu']);
    expect(host.npuProbes, 0, reason: 'the build is asked before the device');
    expect(host.preparedFor, isEmpty);
    // An unread file is offered to both Windows x64 vendors, Intel first.
    expect(host.askedVendors, [NpuStack.intel, NpuStack.nvidiaTensorRtRtx]);
    expect(warnings(printed), [
      contains(
        'npu was requested, but $missing; $nvidiaMissing — trying gpu -> cpu',
      ),
    ]);
    await fallback.close();
  });

  group('a generic bundle on NVIDIA TensorRT-RTX (on-device compile)', () {
    _FakeHost nvidiaHost({
      String os = 'linux',
      String abiName = 'linux_x64',
      NpuStackCheck? nvidia,
      bool npuShips = true,
      Map<String, Exception> failures = const {},
    }) => _FakeHost(
      os: os,
      abiName: abiName,
      npuShips: npuShips,
      stacks: {NpuStack.nvidiaTensorRtRtx: ?nvidia},
      failures: failures,
    );

    for (final (os, abi) in [
      ('linux', 'linux_x64'),
      ('windows', 'windows_x64'),
    ]) {
      test('$abi: with the stack and the device, npu is tried first, on '
          "NVIDIA's dispatch, then gpu, then cpu", () async {
        host = nvidiaHost(
          os: os,
          abiName: abi,
          failures: {'npu': Exception('npu create failed')},
        );
        _install(host);
        final model = await load(
          write('generic.litertlm', _bundle()),
          preferredBackend: PreferredBackend.npu,
        );
        expect(host.attempts.map((a) => a.backend), ['npu', 'gpu']);
        expect(host.preparedFor, contains(NpuStack.nvidiaTensorRtRtx));
        expect(host.preparedFor.toSet(), {NpuStack.nvidiaTensorRtRtx});
        expect(host.npuDispatches.first?.dir, '/fake/npu/nvidiaTensorRtRtx');
        await model.close();
      });
    }

    test('the NPU attempt of a generic bundle keeps the 1024-token CPU/GPU '
        "context floor, and NVIDIA's engine caches go under the app's cache "
        'directory', () async {
      host = nvidiaHost();
      _install(host);
      final path = write('generic.litertlm', _bundle());
      final model =
          await load(
                path,
                preferredBackend: PreferredBackend.npu,
                maxTokens: 512,
              )
              as FfiInferenceModel;
      expect(host.attempts.map((a) => a.backend), ['npu']);
      expect(host.contexts.single, 1024);
      expect(host.nvidiaCaches, [(path, await host.cacheDir())]);
      expect(model.activeBackend, PreferredBackend.npu);
      await model.close();
    });

    test('without the opt-in stack: npu dropped with a WARNING naming why, '
        'then gpu', () async {
      const notEnabled =
          'this app was built without the NVIDIA TensorRT-RTX stack';
      host = nvidiaHost(nvidia: const NpuStackCheck.missing(notEnabled));
      _install(host);
      late InferenceModel model;
      final printed = await printedBy(() async {
        model = await load(
          write('generic.litertlm', _bundle()),
          preferredBackend: PreferredBackend.npu,
        );
      });
      expect(host.attempts.map((a) => a.backend), ['gpu']);
      expect(host.preparedFor, isEmpty);
      expect(warnings(printed), [
        allOf(
          contains('npu was requested'),
          contains(notEnabled),
          contains('trying gpu -> cpu'),
        ),
      ]);
      await model.close();
    });

    test('backendFallback: false refuses the NPU with the reason', () async {
      const notEnabled =
          'this app was built without the NVIDIA TensorRT-RTX stack. Add '
          'nvidia_npu: true and rebuild';
      host = nvidiaHost(nvidia: const NpuStackCheck.missing(notEnabled));
      _install(host);
      await expectLater(
        load(
          write('generic.litertlm', _bundle()),
          preferredBackend: PreferredBackend.npu,
          backendFallback: false,
        ),
        throwsA(
          isA<LiteRtLmBundleException>().having(
            (e) => e.message,
            'message',
            allOf(contains(notEnabled), contains('nvidia_npu')),
          ),
        ),
      );
      expect(host.attempts, isEmpty);
    });

    test('backendFallback: false on a device NVIDIA refuses names the '
        'device, and does not advise the define the app already set', () async {
      host = nvidiaHost(npuShips: false);
      _install(host);
      await expectLater(
        load(
          write('generic.litertlm', _bundle()),
          preferredBackend: PreferredBackend.npu,
          backendFallback: false,
        ),
        throwsA(
          isA<LiteRtLmBundleException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('the fake host has no NPU'),
              isNot(contains('nvidia_npu: true')),
            ),
          ),
        ),
      );
      expect(host.attempts, isEmpty);
    });

    test('every backend in order: npu, then gpu, then cpu', () async {
      host = nvidiaHost(
        failures: {
          'npu': Exception('npu create failed'),
          'gpu': Exception('gpu create failed'),
        },
      );
      _install(host);
      final model = await load(
        write('generic.litertlm', _bundle()),
        preferredBackend: PreferredBackend.npu,
      );
      expect(host.attempts.map((a) => a.backend), ['npu', 'gpu', 'cpu']);
      await model.close();
    });

    test('a device NVIDIA cannot run on: npu dropped with the probe\'s '
        'reason, nothing prepared', () async {
      host = nvidiaHost(npuShips: false);
      _install(host);
      late InferenceModel model;
      final printed = await printedBy(() async {
        model = await load(
          write('generic.litertlm', _bundle()),
          preferredBackend: PreferredBackend.npu,
        );
      });
      expect(host.attempts.map((a) => a.backend), ['gpu']);
      expect(host.preparedFor, isEmpty);
      expect(warnings(printed), [
        allOf(
          contains('npu was requested'),
          contains('the fake host has no NPU'),
          contains('trying gpu -> cpu'),
        ),
      ]);
      await model.close();
    });

    test('a host whose vendors do not compile on the device keeps a generic '
        'bundle off the NPU, nothing asked', () async {
      host = _FakeHost(os: 'android', abiName: 'android_arm64', npuShips: true);
      _install(host);
      final model = await load(
        write('generic.litertlm', _bundle()),
        preferredBackend: PreferredBackend.npu,
      );
      expect(host.attempts.map((a) => a.backend), ['gpu']);
      expect(host.askedVendors, isEmpty);
      await model.close();
    });
  });

  test('an app without the opt-in stack is told so, word for word, and the '
      'device is not probed', () async {
    const notEnabled = 'this app was built without the Qualcomm NPU stack';
    host = _FakeHost(
      os: 'android',
      abiName: 'android_arm64',
      npuShips: true,
      stack: const NpuStackCheck.missing(notEnabled),
      stacks: const {
        NpuStack.googleTensor: NpuStackCheck.missing(
          'this app was built without the Google Tensor NPU bridge',
        ),
      },
    );
    _install(host);
    late InferenceModel model;
    final printed = await printedBy(() async {
      model = await load(
        writeUnread('generic.task'),
        preferredBackend: PreferredBackend.npu,
      );
    });
    expect(host.attempts.map((a) => a.backend), ['gpu']);
    expect(host.npuProbes, 0);
    // Both Android vendors are opt-in: the notice names each one's reason.
    expect(warnings(printed), [
      allOf(
        contains('npu was requested, but $notEnabled'),
        contains('without the Google Tensor NPU bridge'),
        contains('— trying gpu -> cpu'),
      ),
    ]);
    await model.close();
  });

  test('a host no vendor runs on drops the NPU naming its ABI, with nothing '
      'asked', () async {
    for (final (os, abi) in [
      ('macos', 'macos_x64'),
      ('android', 'android_x64'),
      ('windows', 'windows_arm64'),
    ]) {
      host = _FakeHost(os: os, abiName: abi, npuShips: true);
      _install(host);
      late InferenceModel model;
      final printed = await printedBy(() async {
        model = await load(
          writeUnread('unread_$abi.task'),
          preferredBackend: PreferredBackend.npu,
        );
      });
      expect(host.attempts.map((a) => a.backend), ['gpu'], reason: abi);
      expect(host.npuDispatches, [null], reason: abi);
      expect(host.askedVendors, isEmpty, reason: abi);
      expect(warnings(printed), [
        contains('npu was requested, but no NPU dispatch stack ships for $abi'),
      ], reason: abi);
      await model.close();
    }
  });

  test('an unread file on macOS arm64 drops the NPU naming Apple Core AI, '
      'which runs only bundles compiled for it, with nothing asked', () async {
    host = _FakeHost(os: 'macos', abiName: 'macos_arm64', npuShips: true);
    _install(host);
    late InferenceModel model;
    final printed = await printedBy(() async {
      model = await load(
        writeUnread('unread_macos_arm64.task'),
        preferredBackend: PreferredBackend.npu,
      );
    });
    expect(host.attempts.map((a) => a.backend), ['gpu']);
    expect(host.npuDispatches, [null]);
    expect(host.askedVendors, isEmpty);
    expect(warnings(printed), [
      contains(
        'npu was requested, but the NPU of macos_arm64 (Apple Core AI) runs '
        'only bundles compiled for it, and this file could not be read to tell',
      ),
    ]);
    await model.close();
  });

  test(
    'an encoder compiled for an NPU this host has no dispatch for is '
    'refused for what it is, not for the host, and nothing is probed',
    () async {
      host = _FakeHost(os: 'android', abiName: 'android_arm64', npuShips: true);
      _install(host);
      final path = write(
        'vision_e9955.litertlm',
        // The vision encoder runs on the NPU by its stamp, so the load asks
        // for the NPU, and the reachability question would come first without
        // the vendor check.
        _bundle(visionStamp: ('Samsung', 'E9955')),
      );

      for (final (preferredBackend, backendFallback) in [
        (null, false),
        (null, true),
        (PreferredBackend.npu, true),
      ]) {
        await expectLater(
          load(
            path,
            preferredBackend: preferredBackend,
            supportImage: true,
            backendFallback: backendFallback,
          ),
          throwsA(
            isA<LiteRtLmBundleException>()
                .having(
                  (e) => e.problem,
                  'problem',
                  LiteRtLmBundleProblem.unsupportedNpu,
                )
                .having(
                  (e) => e.message,
                  'message',
                  allOf(
                    contains(
                      "vision encoder is compiled for the Samsung "
                      'E9955 NPU',
                    ),
                    contains('(visionBackend: null)'),
                    contains('\nIn flutter_edge_ai: without supportImage.'),
                  ),
                ),
          ),
          reason: '$preferredBackend, backendFallback: $backendFallback',
        );
      }
      expect(host.stackChecks, 0, reason: 'no stack of a foreign vendor');
      expect(host.npuProbes, 0, reason: 'no probe answers for another vendor');
      expect(host.attempts, isEmpty);
    },
  );

  test("the plan's encoder backends reach the client and the model", () async {
    // An encoder on the NPU runs only with a text model on the NPU.
    host = _FakeHost(os: 'android', abiName: 'android_arm64', npuShips: true);
    _install(host);
    final model = await load(
      write(
        'enc.litertlm',
        _bundle(textStamp: ('Qualcomm', 'SM8750'), vision: 'gpu', audio: 'npu'),
      ),
      supportImage: true,
      supportAudio: true,
    );

    expect(host.attempts.single.backend, 'npu');
    expect(host.attempts.single.visionBackend, 'gpu');
    expect(host.attempts.single.audioBackend, 'npu');
    expect(model.activeVisionBackend, PreferredBackend.gpu);
    expect(model.activeAudioBackend, PreferredBackend.npu);
    await model.close();

    final textOnly = await load(
      write('text.litertlm', _bundle(encoders: false)),
      supportImage: true,
    );
    expect(
      textOnly.activeVisionBackend,
      isNull,
      reason: 'the bundle has no vision encoder to run anywhere',
    );
    await textOnly.close();
  });

  test('an encoder compiled for an NPU the host has no dispatch for is '
      'checked only when it is on', () async {
    final path = write(
      'vision_npu.litertlm',
      _bundle(visionStamp: ('Qualcomm', 'SM8750')),
    );
    final textOnly = await load(path);
    expect(host.attempts.map((a) => a.backend), ['gpu']);
    expect(textOnly.activeVisionBackend, isNull);
    await textOnly.close();

    host.attempts.clear();
    await expectLater(
      load(path, supportImage: true),
      throwsA(
        isA<LiteRtLmBundleException>()
            .having(
              (e) => e.problem,
              'problem',
              LiteRtLmBundleProblem.unsupportedNpu,
            )
            .having(
              (e) => e.message,
              'message',
              contains(
                "vision encoder is compiled for the Qualcomm SM8750 NPU, which "
                'runs on android_arm64 and linux_arm64 only, and this is '
                'macos_arm64',
              ),
            ),
      ),
    );
    expect(host.attempts, isEmpty, reason: 'refused before any engine');
  });

  test('an encoder compiled for the NPU next to a generic text model asks for '
      "the app's NPU stack, and is refused before any engine", () async {
    host = _FakeHost(
      os: 'android',
      abiName: 'android_arm64',
      stack: const NpuStackCheck.missing(
        'this build does not bundle the Qualcomm NPU stack',
      ),
    );
    _install(host);
    final path = write(
      'vision_sm8750.litertlm',
      _bundle(visionStamp: ('Qualcomm', 'SM8750')),
    );

    await expectLater(
      load(path, supportImage: true),
      throwsA(
        isA<BackendInitException>().having(
          (e) => e.lastAttempt.error,
          'error',
          isA<NpuDispatchUnavailableException>().having(
            (e) => e.message,
            'message',
            "$path's vision encoder is compiled for the Qualcomm SM8750 NPU "
                'and runs only there, and this build does not bundle the '
                'Qualcomm NPU stack',
          ),
        ),
      ),
    );
    expect(host.stackChecks, 1);
    expect(
      host.npuProbes,
      0,
      reason: 'without the opt-in no vendor library may be opened',
    );
    expect(host.attempts, isEmpty, reason: 'refused before any engine');

    // A text-only load of the same file needs no NPU: GPU, no stack lookup.
    host.stackChecks = 0;
    final textOnly = await load(path);
    expect(host.attempts.map((a) => a.backend), ['gpu']);
    expect(textOnly.activeBackend, PreferredBackend.gpu);
    expect(textOnly.activeVisionBackend, isNull);
    expect(host.stackChecks, 0);
    await textOnly.close();

    // With the stack and an NPU this device reaches, the encoder is still
    // refused: the text model would run on the GPU, which gets no NPU
    // dispatch.
    host = _FakeHost(os: 'android', abiName: 'android_arm64', npuShips: true);
    _install(host);
    await expectLater(
      load(path, supportImage: true),
      throwsA(
        isA<LiteRtLmBundleException>()
            .having(
              (e) => e.problem,
              'problem',
              LiteRtLmBundleProblem.unsupportedNpu,
            )
            .having(
              (e) => e.message,
              'message',
              contains(
                "$path's vision encoder is compiled for the Qualcomm SM8750 "
                'NPU and runs only there, and its text model would be tried '
                'on gpu, not on the NPU alone.',
              ),
            ),
      ),
    );
    expect(host.attempts, isEmpty, reason: 'refused before any engine');
  });

  test('a file that ends inside its header is refused before any '
      'engine', () async {
    final whole = _bundle();
    await expectLater(
      load(write('cut.litertlm', whole.sublist(0, 40))),
      throwsA(
        isA<LiteRtLmBundleException>().having(
          (e) => e.problem,
          'problem',
          LiteRtLmBundleProblem.incomplete,
        ),
      ),
    );
    expect(host.attempts, isEmpty);
  });

  test('a file the reader cannot read loads by the rules that need no '
      'file', () async {
    final newer = _bundle(encoders: false);
    ByteData.sublistView(newer).setUint32(8, 2, Endian.little);
    final malformed = _bundle(encoders: false);
    // A header end past 4 GiB.
    ByteData.sublistView(malformed).setUint32(28, 1, Endian.little);
    final files = {
      'notLitertlm': write('m.task', [0x50, 0x4b, 3, 4, ...List.filled(60, 0)]),
      'unsupportedVersion': write('v2.litertlm', newer),
      'malformed': write('bad.litertlm', malformed),
      'missing': '${root.path}/absent.litertlm',
    };
    for (final MapEntry(key: name, value: path) in files.entries) {
      host.attempts.clear();
      final model = await load(path, supportImage: true);
      expect(host.attempts.map((a) => a.backend), ['gpu'], reason: name);
      expect(
        model.activeVisionBackend,
        PreferredBackend.cpu,
        reason: '$name: an unread file keeps the CPU for its vision encoder',
      );
      await model.close();
    }
  });

  test('a text model compiled for the NPU asks for the app\'s NPU stack '
      'before any NPU probe', () async {
    host = _FakeHost(
      os: 'android',
      abiName: 'android_arm64',
      stack: const NpuStackCheck.missing(
        'this build does not bundle the Qualcomm NPU stack',
      ),
    );
    _install(host);

    await expectLater(
      load(write('npu.litertlm', _bundle(textStamp: ('Qualcomm', 'SM8750')))),
      throwsA(
        isA<BackendInitException>().having(
          (e) => e.lastAttempt.error,
          'error',
          isA<NpuDispatchUnavailableException>().having(
            (e) => e.message,
            'message',
            contains('does not bundle the Qualcomm NPU stack'),
          ),
        ),
      ),
    );
    expect(host.stackChecks, 1);
    expect(
      host.npuProbes,
      0,
      reason: 'without the opt-in no vendor library may be opened',
    );
    expect(host.attempts, isEmpty);
  });

  test('a requested NPU the file rules out is printed with the declared '
      'constraint', () async {
    final path = write('3n.litertlm', _bundle(text: 'cpu,gpu'));
    late InferenceModel model;
    final printed = await printedBy(() async {
      model = await load(path, preferredBackend: PreferredBackend.npu);
    });

    expect(host.attempts.map((a) => a.backend), ['gpu']);
    expect(
      printed.where((l) => l.contains('npu was requested')).single,
      contains(
        'npu was requested, but $path declares that its text model runs on '
        'cpu, gpu (backend_constraint) — trying gpu -> cpu instead',
      ),
    );
    await model.close();
  });

  test('a failed NPU create names the SoC the bundle is compiled for, as a '
      'possible cause', () async {
    host = _FakeHost(
      os: 'android',
      abiName: 'android_arm64',
      npuShips: true,
      failures: {
        'npu': const LiteRtLmEngineCreateException(
          'Failed to create engine on npu: INTERNAL: no dispatch. Model: m',
          nativeCode: 13,
          nativeMessage: 'INTERNAL: no dispatch',
        ),
        'gpu': const LiteRtLmEngineCreateException('gpu create failed'),
      },
    );
    _install(host);

    await expectLater(
      load(
        write(
          'sm8750.litertlm',
          _bundle(textStamp: ('Qualcomm', 'SM8750'), aux: true),
        ),
      ),
      throwsA(
        isA<BackendInitException>()
            .having((e) => e.attempts.length, 'attempts', 1)
            .having(
              (e) => e.lastAttempt.error,
              'error',
              isA<LiteRtLmEngineCreateException>()
                  .having(
                    (e) => e.message,
                    'message',
                    'Failed to create engine on npu: INTERNAL: no dispatch. '
                        'Model: m. The bundle is compiled for the Qualcomm '
                        'SM8750 NPU; if this device is not a Qualcomm SM8750, '
                        'that is the cause.',
                  )
                  .having((e) => e.nativeCode, 'nativeCode', 13)
                  .having(
                    (e) => e.nativeMessage,
                    'nativeMessage',
                    'INTERNAL: no dispatch',
                  ),
            ),
      ),
    );
    expect(host.attempts.map((a) => a.backend), ['npu']);

    // A create that fails on another backend keeps its own message.
    host.attempts.clear();
    await expectLater(
      load(
        write('generic.litertlm', _bundle(text: 'gpu')),
        backendFallback: false,
      ),
      throwsA(
        isA<BackendInitException>().having(
          (e) => (e.lastAttempt.error as LiteRtLmEngineCreateException).message,
          'message',
          'gpu create failed',
        ),
      ),
    );
  });

  group('open sessions at load', () {
    test('an Adreno GPU load gets native open sessions; the same load that '
        'fell back to the CPU is judged on the CPU, which is virtual on '
        'Android', () async {
      host = _FakeHost(os: 'android', abiName: 'android_arm64')
        ..gpuFamily = AndroidGpuFamily.adreno;
      _install(host);
      final path = write('generic.litertlm', _bundle());
      final gpu =
          await load(path, preferredBackend: PreferredBackend.gpu)
              as FfiInferenceModel;
      expect(gpu.activeBackend, PreferredBackend.gpu);
      expect(engineConversationBacking(gpu.engine), OpenSessionBacking.native);
      await gpu.close();

      host = _FakeHost(
        os: 'android',
        abiName: 'android_arm64',
        failures: {'gpu': Exception('no OpenCL')},
      )..gpuFamily = AndroidGpuFamily.adreno;
      _install(host);
      final cpu =
          await load(path, preferredBackend: PreferredBackend.gpu)
              as FfiInferenceModel;
      expect(cpu.activeBackend, PreferredBackend.cpu);
      expect(engineConversationBacking(cpu.engine), OpenSessionBacking.virtual);
      await cpu.close();
    });

    test('a file whose model inputs are read: no linear attention state, '
        'rewound; one that cannot be read: unknown, said once in release '
        'builds, and every conversation is rebuilt', () async {
      final read =
          await load(write('generic.litertlm', _bundle())) as FfiInferenceModel;
      expect(read.noRewindReason, isNull);
      expect(read.filterChannelContent, isTrue);
      await read.close();

      final printed = <String>[];
      final unread = await runZoned(
        () async => await load(writeUnread('model.task')) as FfiInferenceModel,
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => printed.add(line),
        ),
      );
      expect(unread.noRewindReason, contains('could not be read'));
      expect(unread.filterChannelContent, isFalse);
      expect(
        printed.where(
          (l) => l.startsWith('[litertlm_dart] could not read whether'),
        ),
        hasLength(1),
      );
      await unread.close();
    });

    test(
      'a load that asked for the NPU and fell back to the CPU on Android '
      'is judged on the CPU (virtual), not on the NPU it asked for',
      () async {
        host = _FakeHost(
          os: 'android',
          abiName: 'android_arm64',
          npuShips: true,
          stacks: {NpuStack.qualcomm: const NpuStackCheck.missing('off')},
          failures: {
            'npu': Exception('no dispatch'),
            'gpu': Exception('no OpenCL'),
          },
        );
        _install(host);
        final model =
            await load(
                  writeUnread('model.task'),
                  preferredBackend: PreferredBackend.npu,
                )
                as FfiInferenceModel;
        expect(host.attempts.map((a) => a.backend), contains('npu'));
        expect(model.activeBackend, PreferredBackend.cpu);
        expect(
          engineConversationBacking(model.engine),
          OpenSessionBacking.virtual,
        );
        await model.close();
      },
    );
  });
}
