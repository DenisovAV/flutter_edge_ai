// Engine.create on the VM: a synthetic .litertlm on disk, the real bundle
// reader and load plan, and a fake EngineHost in place of the NPU probes and
// the native engine create. It holds what the runtime decides before LiteRT-LM
// is called: the context floor, the GPU activation rules, the encoders, the
// speculative decoding mode, the thread count, the NPU dispatch, and one
// create at a time.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:litertlm_dart/src/ffi/session_ffi.dart' show SessionSettings;
import 'package:litertlm_dart/src/api/engine.dart'
    show checkVisionBudget, liteRtLmToolChoiceRefusal, memoisedRead;
import 'package:litertlm_dart/src/ffi/native_asset_dir.dart'
    show liteRtLmOutsideFlutter;
import 'package:test/test.dart';

import '../litertlm_container_fixture.dart';

typedef _Create = ({
  String backend,
  int? maxTokens,
  BenchmarkTokens? benchmarkTokens,
  bool enableVision,
  String visionBackend,
  bool enableAudio,
  String audioBackend,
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
  int? maxVisionTokensPerImage,
});

/// A client whose conversations are fakes: one create can fail, a send on
/// one fails (it has no native conversation), and [shutdowns] counts closes.
class _BenchClient extends LiteRtLmFfiClient {
  _BenchClient({this.failCreate = false});

  final bool failCreate;
  int shutdowns = 0;
  int conversations = 0;

  @override
  BundleSampler get bundleSampler => const BundleSampler();

  @override
  Future<LiteRtLmConversationHandle> createConversationHandle({
    String? systemMessage,
    String? toolsJson,
    String? messagesJson,
    required Sampler sampling,
    required bool samplingExplicit,
    int? maxOutputTokens,
    required MediaOrder multimodalOrder,
    Constraint? constraint,
    ConversationExtras extras = ConversationExtras.none,
    required bool filterChannelContent,
  }) async {
    if (failCreate) throw StateError('no conversation');
    conversations++;
    return LiteRtLmConversationHandle.forTest(this);
  }

  @override
  Future<void> shutdown() async {
    shutdowns++;
    await super.shutdown();
  }
}

/// A [_BenchClient] that keeps each prefill chunk Engine.create sets.
class _ChunkClient extends _BenchClient {
  final chunks = <(int, String?)>[];

  @override
  void setFreshConversationChunk(int chunk, {String? assumedBecause}) {
    chunks.add((chunk, assumedBecause));
    super.setFreshConversationChunk(chunk, assumedBecause: assumedBecause);
  }
}

/// A [_BenchClient] whose sessions are addresses that count up.
class _SessionClient extends _BenchClient {
  final sessions = <SessionSettings>[];

  @override
  Future<int> createSession(SessionSettings settings) async {
    sessions.add(settings);
    return sessions.length;
  }

  @override
  Future<void> sessionDelete(int session) async {}
}

class _Host extends EngineHost implements LiteRtLmNpuHost {
  _Host({this.abiName = 'macos_arm64', this.npuShips = false, this.client});

  final String abiName;
  final bool npuShips;

  /// The client every create gets; null: a fresh real one.
  final LiteRtLmFfiClient? client;

  @override
  LiteRtLmFfiClient createClient() => client ?? super.createClient();
  final creates = <_Create>[];
  final nativeLevels = <LiteRtLmLogLevel?>[];
  final prepared = <NpuStack>[];
  int creating = 0;
  int mostAtOnce = 0;

  /// Thrown by [initializeClient], as a library that does not load is.
  Object? initializeError;

  @override
  String get abi => abiName;

  @override
  String get operatingSystem => abiName.split('_').first;

  @override
  LiteRtLmNpuHost npuHost(NpuPlatform? platform) => this;

  /// Each `(modelPath, cacheDir)` NVIDIA's cache locations were set for.
  final nvidiaCaches = <(String, String?)>[];

  @override
  void setNvidiaCacheLocations({
    required String modelPath,
    required String? cacheDir,
  }) => nvidiaCaches.add((modelPath, cacheDir));

  @override
  Future<NpuStackCheck> stack(NpuStack vendor) async =>
      const NpuStackCheck.bundled();

  @override
  String? unreachable(NpuStack vendor) => npuShips ? null : 'no NPU here';

  @override
  Future<String> prepareDispatchDir(NpuStack vendor) async {
    prepared.add(vendor);
    return '/prepared/${vendor.name}';
  }

  @override
  Future<bool?> linearAttentionState(String path) async => false;

  /// The Android GPU family the host reports.
  AndroidGpuFamily? gpuFamily;

  /// The library each create went to.
  final libraries = <LiteRtLmLibrary>[];

  @override
  AndroidGpuFamily? androidGpuFamily() => gpuFamily;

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
    if (initializeError case final e?) throw e;
    libraries.add(library);
    // What initialize() records once the library loads.
    client.libraryForTest = library;
    nativeLevels.add(nativeLogLevel);
    mostAtOnce = max(mostAtOnce, ++creating);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    creating--;
    creates.add((
      backend: backend,
      maxTokens: maxTokens,
      benchmarkTokens: benchmarkTokens,
      enableVision: enableVision,
      visionBackend: visionBackend,
      enableAudio: enableAudio,
      audioBackend: audioBackend,
      enableSpeculativeDecoding: enableSpeculativeDecoding,
      speculativeDecodingMode: speculativeDecodingMode,
      speculativeDecodingLenience: speculativeDecodingLenience,
      selectedSignatures: selectedSignatures,
      loraRank: loraRank,
      audioLoraRank: audioLoraRank,
      numThreads: numThreads,
      activationDataType: activationDataType,
      gpuActivationReason: gpuActivationReason,
      npuDispatch: npuDispatch,
      maxVisionTokensPerImage: maxVisionTokensPerImage,
    ));
  }
}

/// A text model (with the `backend_constraint` [text]), the two encoders
/// (vision declaring [vision]), an `LlmMetadata` naming [family] (the
/// `llm_model_type` oneof case: gemma4 = 8, function_gemma = 3), and a text
/// model stamped for [npu] when given.
Uint8List _bundle({
  String? text,
  String? vision,
  int? family,
  int? maxNumTokens,
  (String, String)? npu,
  List<String> signatures = const [],
}) => litertlmContainer(
  [
    (
      type: sectionTfliteModel,
      modelType: 'tf_lite_prefill_decode',
      bytes: tfliteModel({
        if (npu != null) 'LiteRtStamp': liteRtStamp(npu.$1, npu.$2),
      }, signatureKeys: signatures),
    ),
    (
      type: sectionTfliteModel,
      modelType: 'tf_lite_vision_encoder',
      bytes: tfliteModel({}),
    ),
    (
      type: sectionTfliteModel,
      modelType: 'tf_lite_audio_encoder_hw',
      bytes: tfliteModel({}),
    ),
    if (family != null || maxNumTokens != null)
      (
        type: 5,
        modelType: null,
        bytes: [
          if (maxNumTokens != null) ...[0x28, ..._varint(maxNumTokens)],
          if (family != null) ...[0x32, 2, (family << 3) | 2, 0],
        ],
      ),
  ],
  items: {
    0: {'backend_constraint': ?text},
    1: {'backend_constraint': ?vision},
  },
);

List<int> _varint(int value) {
  final bytes = <int>[];
  var v = value;
  while (v >= 0x80) {
    bytes.add((v & 0x7f) | 0x80);
    v >>= 7;
  }
  return bytes..add(v);
}

void main() {
  late Directory dir;
  late _Host host;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('engine_create');
    host = _Host();
    debugEngineHost = host;
  });
  tearDown(() {
    debugEngineHost = null;
    dir.deleteSync(recursive: true);
  });

  String write(String name, Uint8List bytes) {
    final file = File('${dir.path}/$name')..writeAsBytesSync(bytes);
    return file.path;
  }

  Future<Engine> create(
    String path, {
    Backend? backend,
    Backend? visionBackend,
    Backend? audioBackend,
    int? maxNumTokens,
    ActivationDataType? activation,
    SpeculativeDecodingConfig? speculative,
    List<String>? selectedSignatures,
    String? cacheDir,
  }) => Engine.create(
    EngineConfig(
      modelPath: path,
      cacheDir: cacheDir,
      backend: backend,
      visionBackend: visionBackend,
      audioBackend: audioBackend,
      maxNumTokens: maxNumTokens,
      activationDataType: activation,
      speculativeDecoding: speculative,
      selectedSignatures: selectedSignatures,
    ),
  );

  test(
    'a libLiteRtLm the load path marks as not loaded, or not a build this '
    'release drives, is a LiteRtLmLibraryException; a refused setter, an '
    'isolate that did not spawn and a bad argument keep their types',
    () async {
      final generic = write('g.litertlm', _bundle());
      for (final error in <Object>[
        Exception('Failed to load libLiteRtLm.so with RTLD_GLOBAL'),
        ArgumentError('Failed to load dynamic library LiteRtLm.framework'),
        StateError('libLiteRtLm is not C API 1.x'),
        UnsupportedError('LiteRT-LM did not load on macOS'),
      ]) {
        host.initializeError = markLibraryLoadFailure(error);
        await expectLater(
          create(generic),
          throwsA(
            isA<LiteRtLmLibraryException>().having(
              (e) => e.message,
              'message',
              contains('$error'.split(': ').last),
            ),
          ),
          reason: '$error',
        );
      }
      host.initializeError = StateError('settings_set_num_threads failed');
      await expectLater(create(generic), throwsStateError);
      host.initializeError = IsolateSpawnException('out of memory');
      await expectLater(create(generic), throwsA(isA<IsolateSpawnException>()));
      host.initializeError = null;
      await expectLater(
        create(generic, backend: const Backend.cpu(threadCount: 0)),
        throwsArgumentError,
      );
    },
  );

  test('a load failure keeps its type for the adapter, marked', () {
    expect(markLibraryLoadFailure(ArgumentError('x')), isA<ArgumentError>());
    expect(markLibraryLoadFailure(StateError('x')), isA<StateError>());
    expect(markLibraryLoadFailure(Exception('x')), isA<Exception>());
    expect(
      markLibraryLoadFailure(UnsupportedError('x')),
      isA<UnsupportedError>(),
    );
    for (final e in [ArgumentError('x'), StateError('x'), Exception('x')]) {
      expect(markLibraryLoadFailure(e), isA<LibraryLoadFailure>());
    }
  });

  test(
    'the context floor applies to the CPU and the GPU, not the NPU',
    () async {
      final generic = write('g.litertlm', _bundle());
      final cpu = await create(generic, maxNumTokens: 256);
      final gpu = await create(
        generic,
        backend: const Backend.gpu(),
        maxNumTokens: 512,
      );
      host = _Host(abiName: 'android_arm64', npuShips: true);
      debugEngineHost = host;
      final npuFile = write('n.litertlm', _bundle(npu: ('Qualcomm', 'SM8750')));
      final npu = await create(
        npuFile,
        backend: Backend.npu(),
        maxNumTokens: 896,
      );
      expect(
        [cpu.maxNumTokens, gpu.maxNumTokens, npu.maxNumTokens],
        [1024, 1024, 896],
      );
      expect(host.creates.single.maxTokens, 896);
      for (final e in [cpu, gpu, npu]) {
        await e.close();
      }
    },
  );

  test(
    'a generic bundle NVIDIA compiles on the device gets the CPU/GPU floor',
    () async {
      host = _Host(abiName: 'linux_x64', npuShips: true);
      debugEngineHost = host;
      final generic = write('g.litertlm', _bundle());
      final npu = await create(
        generic,
        backend: Backend.npu(),
        maxNumTokens: 512,
      );
      expect(host.prepared, [NpuStack.nvidiaTensorRtRtx]);
      expect(npu.maxNumTokens, 1024);
      expect(host.creates.single.maxTokens, 1024);
      await npu.close();

      // A file the reader cannot read goes to NVIDIA as well, and gets the
      // same floor.
      final unread = write('m.task', Uint8List.fromList(List.filled(64, 7)));
      final npu2 = await create(
        unread,
        backend: Backend.npu(),
        maxNumTokens: 512,
      );
      expect(host.prepared.last, NpuStack.nvidiaTensorRtRtx);
      expect(host.creates.last.maxTokens, 1024);
      await npu2.close();
    },
  );

  test('a bundle compiled for NVIDIA keeps the context it was asked for, as '
      'on every other NPU', () async {
    host = _Host(abiName: 'linux_x64', npuShips: true);
    debugEngineHost = host;
    final file = write('nv.litertlm', _bundle(npu: ('NVIDIA', 'tensorrt-rtx')));
    final npu = await create(file, backend: Backend.npu(), maxNumTokens: 896);
    expect(host.prepared, [NpuStack.nvidiaTensorRtRtx]);
    expect(host.creates.single.maxTokens, 896);
    await npu.close();
  });

  test("NVIDIA's engine caches go under the engine's cacheDir: set for an "
      'NPU load on NVIDIA with a cacheDir, before the create; not without '
      'one, not on the GPU, not for another vendor', () async {
    host = _Host(abiName: 'linux_x64', npuShips: true);
    debugEngineHost = host;
    final generic = write('g.litertlm', _bundle());
    final npu = await create(
      generic,
      backend: Backend.npu(),
      cacheDir: '/cache/app',
    );
    expect(host.nvidiaCaches, [(generic, '/cache/app')]);
    await npu.close();

    // Without a cacheDir it is asked too, to take this package's earlier
    // values back out (LiteRT-LM's default applies).
    final noDir = await create(generic, backend: Backend.npu());
    final gpu = await create(
      generic,
      backend: Backend.gpu(),
      cacheDir: '/cache/app',
    );
    expect(host.nvidiaCaches, [(generic, '/cache/app'), (generic, null)]);
    await noDir.close();
    await gpu.close();

    // Intel's NPU on Windows x64 gets none.
    host = _Host(abiName: 'windows_x64', npuShips: true);
    debugEngineHost = host;
    final ptl = write('ptl.litertlm', _bundle(npu: ('IntelOpenVINO', 'PTL')));
    try {
      final intel = await create(
        ptl,
        backend: Backend.npu(),
        cacheDir: '/cache/app',
      );
      await intel.close();
    } on Object {
      // Whatever else an Intel load needs here, no NVIDIA cache was set.
    }
    expect(host.nvidiaCaches, isEmpty);
  });

  test('no maxNumTokens is left to LiteRT-LM: nothing is sent, and the '
      "engine's rules use the bundle's value, else 4096", () async {
    final declared = write('d.litertlm', _bundle(maxNumTokens: 2048));
    final none = write('n.litertlm', _bundle());
    final small = write('s.litertlm', _bundle(maxNumTokens: 512));
    final engines = [
      await create(declared),
      await create(none),
      await create(small),
      await create(declared, maxNumTokens: 2048),
    ];
    expect(engines.map((e) => e.maxNumTokens), [2048, 4096, 1024, 2048]);
    expect(host.creates.map((c) => c.maxTokens), [
      null,
      null,
      1024,
      2048,
    ], reason: 'a value below the #318 floor is raised and so sent');
    for (final e in engines) {
      await e.close();
    }
  });

  test("a GPU off Apple caps a bundle's context above 4096, as LiteRT-LM "
      'does; Apple keeps it', () async {
    final big = write('b.litertlm', _bundle(maxNumTokens: 32768));
    final mac = await create(big, backend: const Backend.gpu());
    host = _Host(abiName: 'android_arm64');
    debugEngineHost = host;
    final android = await create(big, backend: const Backend.gpu());
    final androidCpu = await create(big);
    expect(
      [mac.maxNumTokens, android.maxNumTokens, androidCpu.maxNumTokens],
      [32768, 4096, 32768],
    );
    expect(host.creates.map((c) => c.maxTokens), [null, null]);
    for (final e in [mac, android, androidCpu]) {
      await e.close();
    }
  });

  test('Gemma 4 with no maxNumTokens and none declared gets 4096, so a GPU '
      'load off Android runs float32', () async {
    final path = write('g4.litertlm', _bundle(family: 8));
    final gpu = await create(path, backend: const Backend.gpu());
    expect(gpu.maxNumTokens, 4096);
    expect(gpu.activationDataType, ActivationDataType.float32);
    expect(host.creates.single.maxTokens, isNull);
    await gpu.close();
  });

  test('a benchmark engine hands LiteRT-LM its token counts; Engine.create '
      'none', () async {
    final path = write('g.litertlm', _bundle());
    final plain = await create(path);
    final bench = await createBenchmarkEngine(EngineConfig(modelPath: path), (
      prefill: 256,
      decode: 128,
    ));
    expect(host.creates.map((c) => c.benchmarkTokens), [
      null,
      (prefill: 256, decode: 128),
    ]);
    // Timed from its turn: the fake create waits 10 ms.
    expect(bench.createTime, greaterThanOrEqualTo(Duration(milliseconds: 10)));
    await plain.close();
    await bench.engine.close();
  });

  test("a benchmark result is LiteRT-LM's last prefill and last decode, with "
      'the engine it ran on; a run without both is a StateError', () async {
    final path = write('g4.litertlm', _bundle(family: 8));
    final engine = await create(path, backend: const Backend.gpu());
    final result = llmBenchmarkResultOf(
      (
        initSeconds: 1.5,
        timeToFirstTokenSeconds: 0.25,
        initToFirstTokenSeconds: 0.0,
        prefill: [
          (tokens: 3, tokensPerSecond: 10.0),
          (tokens: 256, tokensPerSecond: 800.0),
        ],
        decode: [(tokens: 256, tokensPerSecond: 40.0)],
        maxNumTokens: 4096,
      ),
      createTime: const Duration(seconds: 2),
      engine: engine,
    );
    expect(result.initTime, const Duration(milliseconds: 1500));
    expect(result.createTime, const Duration(seconds: 2));
    expect(result.timeToFirstToken, const Duration(milliseconds: 250));
    expect([result.prefillTokenCount, result.decodeTokenCount], [256, 256]);
    expect(
      [result.prefillTokensPerSecond, result.decodeTokensPerSecond],
      [800.0, 40.0],
    );
    expect(result.maxNumTokens, 4096);
    expect(result.backend, const Backend.gpu());
    expect(result.activationDataType, ActivationDataType.float32);
    expect(
      () =>
          llmBenchmarkResultOf(null, createTime: Duration.zero, engine: engine),
      throwsStateError,
    );
    expect(
      () => llmBenchmarkResultOf(
        (
          initSeconds: 0,
          timeToFirstTokenSeconds: 0,
          initToFirstTokenSeconds: 0.0,
          prefill: [(tokens: 256, tokensPerSecond: 1.0)],
          decode: const [],
          maxNumTokens: 0,
        ),
        createTime: Duration.zero,
        engine: engine,
      ),
      throwsStateError,
    );
    await engine.close();
  });

  test("benchmarkInfoOf sums a conversation's turns and keeps the last "
      "decode's speed; a time native did not report is null", () {
    final info = benchmarkInfoOf((
      initSeconds: 0.5,
      timeToFirstTokenSeconds: 0,
      initToFirstTokenSeconds: 0.0,
      prefill: [
        (tokens: 10, tokensPerSecond: 100.0),
        (tokens: 20, tokensPerSecond: 200.0),
      ],
      decode: [
        (tokens: 5, tokensPerSecond: 7.0),
        (tokens: 6, tokensPerSecond: 9.0),
      ],
      maxNumTokens: 4096,
    ));
    expect(
      [info.inputTokens, info.outputTokens, info.totalTokens],
      [30, 11, 41],
    );
    expect(info.tokensPerSecond, 9.0);
    expect(info.initTimeMs, 500.0);
    expect(info.timeToFirstTokenMs, isNull);
    final empty = benchmarkInfoOf((
      initSeconds: 0,
      timeToFirstTokenSeconds: 0,
      initToFirstTokenSeconds: 0.0,
      prefill: const [],
      decode: const [],
      maxNumTokens: 0,
    ));
    expect(empty.tokensPerSecond, isNull);
    expect(empty.totalTokens, 0);
  });

  test('benchmark() closes its engine when the conversation cannot be made '
      'or the send fails, and the failure reaches the caller', () async {
    final path = write('g.litertlm', _bundle());
    for (final failCreate in [true, false]) {
      final client = _BenchClient(failCreate: failCreate);
      host = _Host(client: client);
      debugEngineHost = host;
      await expectLater(
        benchmark(modelPath: path, backend: const Backend.cpu()),
        throwsA(anything),
        reason: failCreate ? 'create' : 'send',
      );
      expect(client.conversations, failCreate ? 0 : 1);
      expect(client.shutdowns, 1, reason: failCreate ? 'create' : 'send');
      expect(host.creates.single.benchmarkTokens, (prefill: 256, decode: 256));
    }
  });

  test('a container the bundle reader refuses still has its declared context '
      'read: one below the #318 floor is raised and sent', () async {
    // A text model that is not a TFLite flatbuffer: the bundle reader refuses
    // it (malformed), LiteRT-LM would still read the LlmMetadata.
    final path = write(
      'r.litertlm',
      litertlmContainer([
        (
          type: sectionTfliteModel,
          modelType: 'tf_lite_prefill_decode',
          bytes: [1, 2, 3, 4, 5, 6, 7, 8],
        ),
        (type: 5, modelType: null, bytes: [0x28, ..._varint(512)]),
      ]),
    );
    expect((await readEngineBundle(path)).info, isNull);
    final engine = await create(path);
    expect(engine.maxNumTokens, 1024);
    expect(host.creates.single.maxTokens, 1024);
    await engine.close();
  });

  test('a file whose declared context cannot be read gets 4096 sent on the '
      'CPU and the GPU, and nothing on the NPU', () async {
    final task = write('m.task', Uint8List.fromList(List.filled(64, 7)));
    final cpu = await create(task);
    final gpu = await create(task, backend: const Backend.gpu());
    expect([cpu.maxNumTokens, gpu.maxNumTokens], [4096, 4096]);
    expect(host.creates.map((c) => c.maxTokens), [4096, 4096]);
    await cpu.close();
    await gpu.close();
  });

  test('integer activations on the GPU are refused for Gemma 4 and '
      'FunctionGemma (measured nonsense on Metal); the CPU and other families '
      'pass them on', () async {
    final g4 = write('g4.litertlm', _bundle(family: 8));
    final fg = write('fg.litertlm', _bundle(family: 3));
    for (final path in [g4, fg]) {
      for (final type in [ActivationDataType.int16, ActivationDataType.int8]) {
        await expectLater(
          create(path, backend: const Backend.gpu(), activation: type),
          throwsA(
            isA<ArgumentError>().having(
              (e) => '${e.message}',
              'message',
              contains('decodes nonsense'),
            ),
          ),
        );
      }
    }
    expect(host.creates, isEmpty, reason: 'refused before create');
    final cpu = await create(g4, activation: ActivationDataType.int8);
    await cpu.close();
    expect(host.creates, hasLength(1));
  });

  test('Gemma 4 on the GPU above 2,048 tokens runs float32; the CPU and a '
      'set value are left alone', () async {
    final path = write('g4.litertlm', _bundle(family: 8));
    final engines = [
      await create(path, backend: const Backend.gpu(), maxNumTokens: 4096),
      await create(path, backend: const Backend.gpu(), maxNumTokens: 2048),
      await create(path, maxNumTokens: 4096),
      await create(
        path,
        backend: const Backend.gpu(),
        maxNumTokens: 4096,
        activation: ActivationDataType.float16,
      ),
    ];
    expect(host.creates.map((c) => c.activationDataType), [0, null, null, 1]);
    expect(
      host.creates.first.gpuActivationReason,
      GpuActivationReason.gemma4LongContext,
    );
    expect(engines.first.activationDataType, ActivationDataType.float32);
    expect(engines[2].activationDataType, isNull, reason: 'CPU');
    for (final e in engines) {
      await e.close();
    }
  });

  test('on an Android GPU, Gemma 4 above 2,048 tokens runs float32 as '
      'elsewhere, with no warning; float16 asked for is honoured', () async {
    host = _Host(abiName: 'android_arm64');
    debugEngineHost = host;
    final path = write('g4.litertlm', _bundle(family: 8));
    final printed = <String>[];
    final engines = await runZoned(
      () async => [
        await create(path, backend: const Backend.gpu(), maxNumTokens: 4096),
        await create(path, backend: const Backend.gpu(), maxNumTokens: 8192),
        await create(
          path,
          backend: const Backend.gpu(),
          maxNumTokens: 4096,
          activation: ActivationDataType.float16,
        ),
      ],
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
    // Wire values: 0 = float32, 1 = float16.
    expect(host.creates.map((c) => c.activationDataType), [0, 0, 1]);
    expect(host.creates.map((c) => c.gpuActivationReason), [
      GpuActivationReason.gemma4LongContext,
      GpuActivationReason.gemma4LongContext,
      null,
    ]);
    expect(printed.where((l) => l.contains('WARNING')), isEmpty);
    for (final e in engines) {
      await e.close();
    }
  });

  test('a FunctionGemma bundle without a declared type runs float32 on the '
      'GPU; a bundle naming no family is left alone', () async {
    final fg = write('fg.litertlm', _bundle(family: 3));
    final none = write('none.litertlm', _bundle());
    final a = await create(fg, backend: const Backend.gpu());
    final b = await create(
      none,
      backend: const Backend.gpu(),
      maxNumTokens: 8192,
    );
    expect(host.creates.map((c) => c.activationDataType), [0, null]);
    expect(
      host.creates.first.gpuActivationReason,
      GpuActivationReason.functionGemmaWithoutKey,
    );
    await a.close();
    await b.close();
  });

  test('null encoders load none; an encoder where the file wants it is the '
      "file's choice", () async {
    final path = write('enc.litertlm', _bundle(vision: 'gpu'));
    final bundle = await readBundleInfo(path);
    expect(bundle.declaredVisionBackend, const Backend.gpu());
    expect(bundle.declaredAudioBackend, const Backend.cpu());
    final none = await create(path);
    final both = await create(
      path,
      visionBackend: bundle.declaredVisionBackend,
      audioBackend: bundle.declaredAudioBackend,
    );
    expect(host.creates.first.enableVision, isFalse);
    expect(host.creates.first.enableAudio, isFalse);
    expect(
      (
        host.creates.last.enableVision,
        host.creates.last.visionBackend,
        host.creates.last.enableAudio,
        host.creates.last.audioBackend,
      ),
      (true, 'gpu', true, 'cpu'),
      reason: 'vision and audio are not swapped',
    );
    expect(both.visionBackend, const Backend.gpu());
    expect(both.audioBackend, const Backend.cpu());
    await none.close();
    await both.close();
  });

  test('an encoder asked for a backend its file excludes is refused before '
      'any engine', () async {
    final path = write('enc.litertlm', _bundle(vision: 'gpu'));
    await expectLater(
      create(path, visionBackend: const Backend.cpu()),
      throwsA(isA<LiteRtLmBundleException>()),
    );
    expect(host.creates, isEmpty);
  });

  test('a visual token budget needs a vision encoder and one of the '
      "bundle's vision budgets; it reaches the engine's settings", () async {
    final path = write('g.litertlm', _bundle());
    await expectLater(
      Engine.create(EngineConfig(modelPath: path, visualTokenBudget: 140)),
      throwsA(
        isA<ArgumentError>().having(
          (e) => '${e.message}',
          'message',
          contains('needs a vision encoder'),
        ),
      ),
    );
    // This bundle's vision encoder has no vision_<N> signatures.
    await expectLater(
      Engine.create(
        EngineConfig(
          modelPath: path,
          visionBackend: const Backend.cpu(),
          visualTokenBudget: 140,
        ),
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => '${e.message}',
          'message',
          contains('no budget signatures'),
        ),
      ),
    );
    expect(host.creates, isEmpty);
    // A file the reader does not know is left to native, which gets it.
    final unknown = write('m.task', Uint8List.fromList(List.filled(64, 7)));
    await (await Engine.create(
      EngineConfig(
        modelPath: unknown,
        visionBackend: const Backend.cpu(),
        visualTokenBudget: 70,
      ),
    )).close();
    expect(host.creates.single.maxVisionTokensPerImage, 70);
  });

  test('memoisedRead: nothing runs before the first ask, then one read, its '
      'error kept for every ask and never left unhandled', () async {
    var reads = 0;
    final read = memoisedRead<List<int>?>(() async {
      reads++;
      throw const FormatException('unreadable vision section');
    });
    // An eager read would have run (and its error gone unhandled) here.
    await Future<void>.delayed(Duration.zero);
    expect(reads, 0);
    await expectLater(read(), throwsFormatException);
    await expectLater(read(), throwsFormatException);
    expect(reads, 1);
  });

  test(
    'checkVisionBudget: one of the budgets, at most the engine\'s',
    () async {
      Future<List<int>?> budgets() => Future.value(const [70, 140, 280]);
      await checkVisionBudget(
        140,
        visionLoaded: true,
        budgets: budgets,
        modelPath: 'm',
      );
      for (final (budget, engine) in [(100, null), (280, 140)]) {
        await expectLater(
          checkVisionBudget(
            budget,
            visionLoaded: true,
            budgets: budgets,
            modelPath: 'm',
            engineBudget: engine,
          ),
          throwsArgumentError,
        );
      }
    },
  );

  test(
    'speculative decoding: off and on keep the boolean, adaptive or a '
    'lenience go through the config; the thread count reaches the CPU only',
    () async {
      final path = write('g.litertlm', _bundle());
      for (final speculative in [
        SpeculativeDecodingConfig(mode: SpeculativeDecodingMode.off),
        SpeculativeDecodingConfig(mode: SpeculativeDecodingMode.on),
        SpeculativeDecodingConfig(mode: SpeculativeDecodingMode.adaptive),
        null,
        SpeculativeDecodingConfig(
          mode: SpeculativeDecodingMode.on,
          lenience: 0.25,
        ),
        // A lenience alone: the config carries it, the mode stays the
        // runtime's, as Swift leaves it.
        SpeculativeDecodingConfig(lenience: 0.5),
        SpeculativeDecodingConfig(),
      ]) {
        await (await create(path, speculative: speculative)).close();
      }
      expect(
        host.creates.map(
          (c) => (
            c.enableSpeculativeDecoding,
            c.speculativeDecodingMode,
            c.speculativeDecodingLenience,
          ),
        ),
        [
          (false, null, null),
          (true, null, null),
          (null, 2, null),
          (null, null, null),
          (null, 1, 0.25),
          (null, null, 0.5),
          (null, null, null),
        ],
      );
      host.creates.clear();
      await (await create(
        path,
        backend: const Backend.cpu(threadCount: 3),
      )).close();
      await (await create(path, backend: const Backend.gpu())).close();
      expect(host.creates.map((c) => c.numThreads), [3, null]);
    },
  );

  test('speculation on or adaptive in a conversation or a session needs an '
      'engine created speculating; a lenience alone or off does not', () async {
    final path = write('g.litertlm', _bundle());
    final client = _SessionClient();
    host = _Host(client: client);
    debugEngineHost = host;
    final plain = await create(path);
    for (final mode in [
      SpeculativeDecodingMode.on,
      SpeculativeDecodingMode.adaptive,
    ]) {
      final asked = SpeculativeDecodingConfig(mode: mode);
      await expectLater(
        plain.createConversation(
          ConversationConfig(speculativeDecoding: asked),
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('drafter at engine create only'),
          ),
        ),
      );
      await expectLater(
        plain.createSession(SessionConfig(speculativeDecoding: asked)),
        throwsArgumentError,
      );
    }
    for (final fine in [
      SpeculativeDecodingConfig(lenience: 0.5),
      SpeculativeDecodingConfig(mode: SpeculativeDecodingMode.off),
    ]) {
      await (await plain.createConversation(
        ConversationConfig(speculativeDecoding: fine),
      )).close();
    }
    await plain.close();
    final speculating = await create(
      path,
      speculative: SpeculativeDecodingConfig(
        mode: SpeculativeDecodingMode.adaptive,
      ),
    );
    await (await speculating.createConversation(
      ConversationConfig(
        speculativeDecoding: SpeculativeDecodingConfig(
          mode: SpeculativeDecodingMode.on,
        ),
      ),
    )).close();
    await (await speculating.createSession(
      SessionConfig(
        speculativeDecoding: SpeculativeDecodingConfig(
          mode: SpeculativeDecodingMode.on,
        ),
      ),
    )).close();
    expect(client.sessions.single.speculativeMode, 1);
    await speculating.close();
  });

  test(
    'createSession is refused by name on the PowerVR GPU and the MediaTek '
    'NPU, where several native contexts were measured broken; Adreno and '
    'Qualcomm get one, and a sampler set on an NPU is said to be ignored',
    () async {
      final client = _SessionClient();
      host = _Host(abiName: 'android_arm64', npuShips: true, client: client)
        ..gpuFamily = AndroidGpuFamily.powerVr;
      debugEngineHost = host;
      final generic = write('g.litertlm', _bundle());
      final powerVr = await create(generic, backend: const Backend.gpu());
      await expectLater(
        powerVr.createSession(),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => '${e.message}',
            'message',
            contains('PowerVR'),
          ),
        ),
      );
      await powerVr.close();
      host.gpuFamily = AndroidGpuFamily.adreno;
      final adreno = await create(generic, backend: const Backend.gpu());
      await (await adreno.createSession()).close();
      await adreno.close();

      final mediatek = await create(
        write('m.litertlm', _bundle(npu: ('MediaTek', 'MT6989'))),
        backend: Backend.npu(),
      );
      await expectLater(
        mediatek.createSession(),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => '${e.message}',
            'message',
            contains('#4256'),
          ),
        ),
      );
      await mediatek.close();

      final qualcomm = await create(
        write('q.litertlm', _bundle(npu: ('Qualcomm', 'SM8750'))),
        backend: Backend.npu(),
      );
      client.loadedModelForTest(backend: 'npu');
      final printed = <String>[];
      await runZoned(
        () async {
          await (await qualcomm.createSession()).close();
          expect(printed, isEmpty, reason: 'no sampler set: nothing said');
          await (await qualcomm.createSession(
            SessionConfig(
              samplerConfig: SamplerConfig(
                topK: 8,
                topP: 0.9,
                temperature: 0.7,
              ),
            ),
          )).close();
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      expect(
        printed.where((l) => l.contains('decodes greedily')),
        hasLength(1),
      );
      await qualcomm.close();
    },
  );

  test('on the MediaTek NPU the prefill chunk is read from the bundle as '
      "LiteRT-LM's NPU executor reads it, selectedSignatures aside, or "
      'assumed with a release-visible note; no other engine, and no benchmark '
      'engine, is given one (LiteRT-LM #4256)', () async {
    final client = _ChunkClient();
    host = _Host(abiName: 'android_arm64', npuShips: true, client: client);
    debugEngineHost = host;
    final printed = <String>[];
    await runZoned(
      () async {
        const keys = [
          'decode',
          'prefill_mask_64',
          'prefill_256',
          'prefill_128',
        ];
        final read = await create(
          write(
            'm.litertlm',
            _bundle(npu: ('MediaTek', 'MT6989'), signatures: keys),
          ),
          backend: Backend.npu(),
        );
        await read.close();
        final selected = await create(
          write(
            's.litertlm',
            _bundle(npu: ('MediaTek', 'MT6989'), signatures: keys),
          ),
          backend: Backend.npu(),
          selectedSignatures: ['decode', 'prefill_128'],
        );
        await selected.close();
        expect(
          printed.where((l) => l.contains('WARNING')),
          isEmpty,
          reason: 'a chunk read is not said',
        );
        final none = await create(
          write('n.litertlm', _bundle(npu: ('MediaTek', 'MT6989'))),
          backend: Backend.npu(),
        );
        await none.close();
        final qualcomm = await create(
          write(
            'q.litertlm',
            _bundle(npu: ('Qualcomm', 'SM8750'), signatures: keys),
          ),
          backend: Backend.npu(),
        );
        await qualcomm.close();
        final bench = await createBenchmarkEngine(
          EngineConfig(
            modelPath: write(
              'b.litertlm',
              _bundle(npu: ('MediaTek', 'MT6989'), signatures: keys),
            ),
            backend: Backend.npu(),
          ),
          (prefill: 128, decode: 16),
        );
        await bench.engine.close();
      },
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
    expect(client.chunks, [
      (256, null),
      (256, null),
      (128, 'its main model names no prefill_<N> signature'),
    ]);
    final warnings = printed.where((l) => l.contains('WARNING'));
    expect(warnings, hasLength(1));
    expect(warnings.single, contains('128 tokens is assumed'));
    expect(warnings.single, contains('#4256'));
  });

  test('a tool choice other than auto: applied for Gemma 3, Gemma 3n, Gemma 4 '
      'and FunctionGemma, refused by name for another family, a bundle naming '
      'none and one whose family cannot be read', () async {
    expect(liteRtLmToolChoiceRefusal(LlmModelFamily.gemma3), isNull);
    expect(liteRtLmToolChoiceRefusal(LlmModelFamily.gemma3n), isNull);
    expect(liteRtLmToolChoiceRefusal(LlmModelFamily.gemma4), isNull);
    expect(liteRtLmToolChoiceRefusal(LlmModelFamily.functionGemma), isNull);
    expect(
      liteRtLmToolChoiceRefusal(LlmModelFamily.other),
      contains('drops it'),
    );
    expect(
      liteRtLmToolChoiceRefusal(LlmModelFamily.qwen4),
      contains('refused for Qwen4'),
    );
    expect(liteRtLmToolChoiceRefusal(null), contains('names no model'));
    expect(
      liteRtLmToolChoiceRefusal(LlmModelFamily.gemma4, readError: 'truncated'),
      contains('could not be read (truncated)'),
    );

    host = _Host(client: _BenchClient());
    debugEngineHost = host;
    Future<Object?> sendError(Engine engine, ToolChoice choice) async {
      final conversation = await engine.createConversation(
        ConversationConfig(
          tools: [Tool(name: 'f', description: 'f')],
        ),
      );
      try {
        await conversation
            .sendMessageStream(Message.user('hi'), toolChoice: choice)
            .drain<void>();
        return null;
      } catch (e) {
        return e;
      } finally {
        await conversation.close();
      }
    }

    // 5 = qwen3: LiteRT-LM drops the choice.
    for (final family in [5, null]) {
      final engine = await create(
        write('f$family.litertlm', _bundle(family: family)),
      );
      expect(
        await sendError(engine, ToolChoice.none),
        isA<UnsupportedError>().having(
          (e) => '${e.message}',
          'message',
          contains('tool choice other than auto is refused'),
        ),
        reason: 'family $family',
      );
      // Auto is what every family applies: it goes on to the send.
      expect(
        await sendError(engine, ToolChoice.auto),
        isNot(isA<UnsupportedError>()),
      );
      await engine.close();
    }
    for (final family in [8, 4]) {
      final engine = await create(
        write('f$family.litertlm', _bundle(family: family)),
      );
      expect(
        await sendError(engine, ToolChoice.required),
        isNot(isA<UnsupportedError>()),
        reason: 'family $family',
      );
      await engine.close();
    }
  });

  group('a GPU_ARTISAN bundle', () {
    /// Gemma 4 26B A4B's `-gpu` shape: an artisan text decoder, a vision
    /// encoder and an LlmMetadata naming Gemma 4 with an 8K context.
    Uint8List artisanBundle() => litertlmContainer([
      (
        type: sectionTfliteModel,
        modelType: 'tf_lite_artisan_text_decoder',
        bytes: tfliteModel({}),
      ),
      (
        type: sectionTfliteModel,
        modelType: 'tf_lite_vision_encoder',
        bytes: tfliteModel({}),
      ),
      (
        type: 5,
        modelType: null,
        bytes: [0x28, ..._varint(8192), 0x32, 2, (8 << 3) | 2, 0],
      ),
    ]);

    test('goes to Google\'s library on the GPU; another bundle '
        'stays on this package\'s', () async {
      final path = write('a-gpu.litertlm', artisanBundle());
      final engines = [
        await create(path, backend: const Backend.gpu()),
        await create(path, backend: const Backend.gpu(), maxNumTokens: 8192),
        await create(
          write('g4.litertlm', _bundle(family: 8)),
          backend: const Backend.gpu(),
        ),
      ];
      expect(host.libraries, [
        LiteRtLmLibrary.gpuArtisan,
        LiteRtLmLibrary.gpuArtisan,
        LiteRtLmLibrary.own,
      ]);
      expect(host.creates.map((c) => c.backend), ['gpu', 'gpu', 'gpu']);
      expect(engines.map(engineRunsGpuArtisan), [true, true, false]);
      expect(
        engineConversationBacking(engines.first),
        OpenSessionBacking.virtual,
        reason: 'several native conversations on it have not been run',
      );
      for (final e in engines) {
        await e.close();
      }
    });

    test('the CPU and the NPU are refused by name before any engine', () async {
      final path = write('a-gpu.litertlm', artisanBundle());
      // An unset backend is the CPU here.
      for (final backend in [null, const Backend.cpu(), Backend.npu()]) {
        await expectLater(
          create(path, backend: backend),
          throwsA(
            isA<LiteRtLmBundleException>()
                .having(
                  (e) => e.problem,
                  'problem',
                  LiteRtLmBundleProblem.wrongBackend,
                )
                .having(
                  (e) => e.message,
                  'message',
                  contains('GPU_ARTISAN build'),
                ),
          ),
        );
      }
      expect(host.creates, isEmpty);
    });

    test('Gemma 4\'s float32 rule is not applied above 2,048 tokens; a type '
        'the caller sets is sent', () async {
      final path = write('a-gpu.litertlm', artisanBundle());
      final engines = [
        await create(path, backend: const Backend.gpu(), maxNumTokens: 4096),
        await create(path, backend: const Backend.gpu()),
        await create(
          path,
          backend: const Backend.gpu(),
          maxNumTokens: 4096,
          activation: ActivationDataType.float32,
        ),
      ];
      expect(host.creates.map((c) => c.activationDataType), [null, null, 0]);
      expect(host.creates.map((c) => c.gpuActivationReason), [
        null,
        null,
        null,
      ]);
      expect(engines.first.activationDataType, isNull);
      for (final e in engines) {
        await e.close();
      }
    });

    test('a tool choice other than auto is refused by name before the send; '
        'auto goes on to it', () async {
      host = _Host(client: _BenchClient());
      debugEngineHost = host;
      final engine = await create(
        write('a-gpu.litertlm', artisanBundle()),
        backend: const Backend.gpu(),
      );
      final conversation = await engine.createConversation(
        ConversationConfig(
          tools: [Tool(name: 'f', description: 'f')],
        ),
      );
      Future<Object?> sendError(ToolChoice choice) async {
        try {
          await conversation
              .sendMessageStream(Message.user('hi'), toolChoice: choice)
              .drain<void>();
          return null;
        } catch (e) {
          return e;
        }
      }

      for (final choice in [
        ToolChoice.none,
        ToolChoice.required,
        const ToolChoice.forcedFunction('f'),
        const ToolChoice.allowedTools(['f']),
      ]) {
        expect(
          await sendError(choice),
          isA<UnsupportedError>().having(
            (e) => '${e.message}',
            'message',
            gpuArtisanToolChoiceRefusal,
          ),
          reason: '$choice',
        );
      }
      expect(await sendError(ToolChoice.auto), isNot(isA<UnsupportedError>()));
      await conversation.close();
      await engine.close();
    });
  });

  test(
    'the NPU: a prepared directory is used as it is, else the vendor '
    'prepares one; an unreachable NPU is refused before any engine',
    () async {
      final path = write('n.litertlm', _bundle(npu: ('Qualcomm', 'SM8750')));
      host = _Host(abiName: 'android_arm64', npuShips: true);
      debugEngineHost = host;
      final given = await create(
        path,
        backend: Backend.npu(dispatchDir: '/mine'),
      );
      final prepared = await create(path, backend: Backend.npu());
      expect(host.creates.map((c) => c.npuDispatch?.dir), [
        '/mine',
        '/prepared/qualcomm',
      ]);
      expect(engineNpuVendor(prepared), NpuStack.qualcomm);
      await given.close();
      await prepared.close();

      host = _Host(abiName: 'android_arm64');
      debugEngineHost = host;
      await expectLater(
        create(path, backend: Backend.npu()),
        throwsA(isA<NpuDispatchUnavailableException>()),
      );
      expect(host.creates, isEmpty);
    },
  );

  test('a bundle compiled for an NPU is refused on the GPU', () async {
    final path = write('n.litertlm', _bundle(npu: ('Qualcomm', 'SM8750')));
    await expectLater(
      create(path, backend: const Backend.gpu()),
      throwsA(isA<LiteRtLmBundleException>()),
    );
    expect(host.creates, isEmpty);
  });

  test(
    'createEngineWithBundle decides from the bundle it is given, without '
    'reading the file again; one read from another file is refused',
    () async {
      final path = write('n.litertlm', _bundle(npu: ('Qualcomm', 'SM8750')));
      final read = await readEngineBundle(path);
      // The file now holds a generic bundle: a create that read it again would
      // load it on the GPU.
      write('n.litertlm', _bundle());
      final config = EngineConfig(
        modelPath: path,
        backend: const Backend.gpu(),
      );
      await expectLater(
        createEngineWithBundle(config, read),
        throwsA(isA<LiteRtLmBundleException>()),
      );
      expect(host.creates, isEmpty);
      final engine = await Engine.create(config);
      expect(host.creates.single.backend, 'gpu');
      await engine.close();
      expect(
        () => createEngineWithBundle(
          EngineConfig(modelPath: '${dir.path}/other.litertlm'),
          read,
        ),
        throwsArgumentError,
      );
    },
  );

  test('the tool-call reader createEngineWithBundle takes is the one its '
      'conversations replay with; Engine.create reads native calls', () async {
    host = _Host(abiName: 'ios_arm64');
    debugEngineHost = host;
    final path = write('g.litertlm', _bundle());
    List<({String name, Map<String, Object?> arguments})> reader(String raw) =>
        const [];
    final withReader = await createEngineWithBundle(
      EngineConfig(modelPath: path),
      await readEngineBundle(path),
      toolCallsOf: reader,
    );
    final plain = await Engine.create(EngineConfig(modelPath: path));
    final a = await withReader.createConversation();
    final b = await plain.createConversation();
    expect(
      (conversationHandle(a) as VirtualConversationHandle).toolCallsOf,
      same(reader),
    );
    expect(
      (conversationHandle(b) as VirtualConversationHandle).toolCallsOf,
      same(nativeToolCalls),
    );
    await a.close();
    await b.close();
    await withReader.close();
    await plain.close();
  });

  test(
    'the LoRA ranks reach the engine settings as given; null sends none',
    () async {
      final path = write('g.litertlm', _bundle());
      final engine = await Engine.create(
        EngineConfig(
          modelPath: path,
          audioBackend: const Backend.cpu(),
          loraRank: 32,
          audioLoraRank: 8,
        ),
      );
      expect(host.creates.last.loraRank, 32);
      expect(host.creates.last.audioLoraRank, 8);
      await engine.close();
      final plain = await Engine.create(EngineConfig(modelPath: path));
      expect(host.creates.last.loraRank, isNull);
      expect(host.creates.last.audioLoraRank, isNull);
      await plain.close();
    },
  );

  test('an audio LoRA rank without an audio encoder is refused before any '
      'engine; 0 is none and passes', () async {
    final path = write('g.litertlm', _bundle());
    await expectLater(
      Engine.create(EngineConfig(modelPath: path, audioLoraRank: 8)),
      throwsA(
        isA<ArgumentError>()
            .having((e) => e.name, 'name', 'audioLoraRank')
            .having((e) => '${e.message}', 'message', contains('audioBackend')),
      ),
    );
    expect(host.creates, isEmpty);
    final none = await Engine.create(
      EngineConfig(modelPath: path, audioLoraRank: 0),
    );
    expect(host.creates.single.audioLoraRank, 0);
    await none.close();
  });

  test('a CPU thread count below 1 is refused before any engine', () async {
    final path = write('g.litertlm', _bundle());
    for (final count in [0, -2]) {
      await expectLater(
        create(path, backend: Backend.cpu(threadCount: count)),
        throwsArgumentError,
      );
    }
    expect(host.creates, isEmpty);
    final engine = await create(
      path,
      backend: const Backend.cpu(threadCount: 2),
    );
    expect(host.creates.single.numThreads, 2);
    await engine.close();
  });

  test('creates run one at a time across engines', () async {
    final path = write('g.litertlm', _bundle());
    final engines = await Future.wait([
      for (var i = 0; i < 3; i++) create(path),
    ]);
    expect(host.mostAtOnce, 1);
    for (final e in engines) {
      await e.close();
    }
  });

  test('each create takes the native log level set when it was asked for, '
      'not when its turn came', () async {
    final path = write('g.litertlm', _bundle());
    LiteRtLmLog.nativeLevel = LiteRtLmLogLevel.silent;
    final quiet = create(path);
    LiteRtLmLog.nativeLevel = null;
    final plain = create(path);
    for (final e in await Future.wait([quiet, plain])) {
      await e.close();
    }
    expect(host.nativeLevels, [LiteRtLmLogLevel.silent, null]);
  });

  test('dart test is a plain Dart program, and there the GPU and the NPU, '
      'for the engine and its encoders, reach the engine create: a re-added '
      'plain-Dart refusal fails here', () async {
    expect(liteRtLmOutsideFlutter, isTrue);
    host = _Host(abiName: 'linux_arm64', npuShips: true);
    debugEngineHost = host;
    final generic = write('g.litertlm', _bundle());
    final npu = write('n.litertlm', _bundle(npu: ('Qualcomm', 'SM8750')));
    for (final (path, backend, vision) in [
      (generic, const Backend.gpu(), null),
      (generic, const Backend.gpu(), const Backend.gpu()),
      (npu, Backend.npu(), null),
    ]) {
      final engine = await create(
        path,
        backend: backend,
        visionBackend: vision,
      );
      await engine.close();
    }
    expect([for (final c in host.creates) c.backend], ['gpu', 'gpu', 'npu']);
    expect(host.creates[1].visionBackend, 'gpu');
    expect(host.prepared, [NpuStack.qualcomm]);
    // What only the load plan refuses, in an app too: a file compiled for an
    // NPU on the CPU.
    await expectLater(
      create(npu, backend: const Backend.cpu()),
      throwsA(isA<LiteRtLmBundleException>()),
    );
  });
}
