@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:litertlm_dart/src/api/conversation.dart' show mediaRefusal;
import 'package:litertlm_dart/src/ffi/session_ffi.dart' show SessionSettings;
import 'package:test/test.dart';

import '../litertlm_container_fixture.dart';

final class _CapturingHost extends EngineHost {
  _CapturingHost();

  int? lastKvCacheType;
  String? lastBackend;
  SessionSettings? lastSessionSettings;

  @override
  String get abi => 'macos_arm64';

  @override
  Future<bool?> linearAttentionState(String path) async => false;

  @override
  LiteRtLmFfiClient createClient() => _CapturingClient(this);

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
    int? kvCacheType,
    LiteRtLmLibrary library = LiteRtLmLibrary.own,
  }) async {
    lastBackend = backend;
    lastKvCacheType = kvCacheType;
    client.libraryForTest = library;
  }
}

final class _CapturingClient extends LiteRtLmFfiClient {
  _CapturingClient(this._host);
  final _CapturingHost _host;

  @override
  Future<int> createSession(SessionSettings settings) async {
    _host.lastSessionSettings = settings;
    return 0x100;
  }

  @override
  Future<void> shutdown() async {}
}

final class _ScriptedHandle implements ConversationHandle {
  _ScriptedHandle(this._rounds);

  final List<List<String>> _rounds;
  int _index = 0;

  @override
  Future<int?> tokenCount(String text) async => 1;

  @override
  Stream<String> chat(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) => throw UnimplementedError();

  @override
  Stream<String> chatRaw(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) => throw UnimplementedError();

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) => Stream.fromIterable(_rounds[_index++]);

  @override
  void cancelGeneration() {}

  @override
  Future<StoppedTurnRewind> rewindStoppedTurn(
    Map<String, Object?>? partialReply,
  ) async => StoppedTurnRewind.unsupported;

  @override
  BenchmarkInfo getSessionMetrics() => const BenchmarkInfo();

  @override
  NativeBenchmark? getNativeBenchmark() => null;

  @override
  NativeLastTurnEnd? get lastTurnEnd => NativeLastTurnEnd.completed;

  @override
  int? get lastTurnCode => 0;

  @override
  Future<void> close() async {}
}

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('v021_api_');
  });

  tearDown(() {
    debugEngineHost = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  group('ExecutorStats and end-of-turn messages', () {
    test('fromJson parses leniently and preserves equality/hashCode', () {
      final a = ExecutorStats.fromJson({
        'module_name': 'llm',
        'metrics': {
          'plain_steps': 5,
          'bad_nan': double.nan,
          'bad_inf': double.infinity,
          'bad_str': 'nope',
          'ratio': 1.5,
        },
        'latencies_us': {'prefill': 1200, 'bad_float': 1.5, 'bad': 'x'},
        'substats': [
          {
            'module_name': 'sub',
            'metrics': {'n': 2},
          },
          'ignored',
        ],
      });
      final b = ExecutorStats(
        moduleName: 'llm',
        metrics: {'plain_steps': 5.0, 'ratio': 1.5},
        latenciesInMicroseconds: {'prefill': 1200},
        substats: [
          ExecutorStats(moduleName: 'sub', metrics: {'n': 2.0}),
        ],
      );
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a.metrics.containsKey('bad_nan'), isFalse);
      expect(a.metrics.containsKey('bad_inf'), isFalse);
      expect(a.latenciesInMicroseconds.containsKey('bad_float'), isFalse);
      expect(a.substats.single.moduleName, 'sub');
    });

    test('Message.isEndOfTurn and messageJson omits end-of-turn fields', () {
      final stats = ExecutorStats(moduleName: 'm');
      final marker = Message(
        role: Role.model,
        finishReason: 'stop',
        executorStats: stats,
      );
      expect(marker.isEndOfTurn, isTrue);

      final withText = Message(
        role: Role.model,
        contents: [Content.text('hi')],
        finishReason: 'stop',
        executorStats: stats,
      );
      expect(withText.isEndOfTurn, isFalse);

      final statsOnly = Message(role: Role.model, executorStats: stats);
      expect(statsOnly.isEndOfTurn, isTrue);

      final withDynamicSubstat = ExecutorStats.fromJson({
        'module_name': 'llm',
        'substats': [
          <Object?, Object?>{
            'module_name': 'nested',
            'metrics': {'a': 1},
          },
        ],
      });
      expect(withDynamicSubstat.substats.single.moduleName, 'nested');

      final wire = messageJson(withText);
      expect(wire.containsKey('finish_reason'), isFalse);
      expect(wire.containsKey('executor_stats'), isFalse);

      final parsed = messageFromChunk(
        jsonEncode({
          'role': 'assistant',
          'finish_reason': 'max_tokens',
          'executor_stats': {
            'module_name': 'decode',
            'metrics': {'steps': 4},
          },
        }),
      );
      expect(parsed.isEndOfTurn, isTrue);
      expect(parsed.finishReason, 'max_tokens');
      expect(parsed.executorStats?.moduleName, 'decode');
      expect(parsed.executorStats?.metrics, {'steps': 4.0});
    });

    test('Conversation withholds intermediate end-of-turn on automatic tools '
        'and preserves final end-of-turn on sendMessage', () async {
      final handle = _ScriptedHandle([
        [
          jsonEncode({
            'role': 'assistant',
            'tool_calls': [
              {
                'type': 'function',
                'function': {'name': 'ping', 'arguments': {}},
              },
            ],
          }),
          jsonEncode({
            'role': 'assistant',
            'finish_reason': 'stop',
            'executor_stats': {'module_name': 'round1'},
          }),
        ],
        [
          jsonEncode({'role': 'assistant', 'content': 'pong'}),
          jsonEncode({
            'role': 'assistant',
            'finish_reason': 'stop',
            'executor_stats': {'module_name': 'round2'},
          }),
        ],
      ]);
      final conv = conversationForTest(
        handle,
        config: ConversationConfig(
          tools: [
            Tool(name: 'ping', execute: (_) => {'ok': true}),
          ],
        ),
      );
      final chunks = await conv.sendMessageStream(Message.user('go')).toList();
      expect(chunks.where((m) => m.isEndOfTurn).length, 1);
      expect(chunks.last.isEndOfTurn, isTrue);
      expect(chunks.last.executorStats?.moduleName, 'round2');
      expect(chunks.map((m) => m.text).join(), 'pong');

      final handle2 = _ScriptedHandle([
        [
          jsonEncode({'role': 'assistant', 'content': 'done'}),
          jsonEncode({
            'role': 'assistant',
            'finish_reason': 'max_tokens',
            'executor_stats': {'module_name': 'final'},
          }),
        ],
      ]);
      final conv2 = conversationForTest(handle2);
      final reply = await conv2.sendMessage(Message.user('hi'));
      expect(reply.text, 'done');
      expect(reply.finishReason, 'max_tokens');
      expect(reply.executorStats?.moduleName, 'final');
    });
  });

  group('VideoFrame and VideoFramesContent', () {
    test('validates constructors and serializes to wire JSON', () {
      expect(
        () => VideoFrame.pixels(Uint8List(3), width: 2, height: 2),
        throwsArgumentError,
      );
      expect(
        () => VideoFrame.pixels(Uint8List(12), width: 0, height: 2),
        throwsArgumentError,
      );
      expect(
        () => VideoFrame.imageBytes(Uint8List.fromList([1]), timestamp: -0.1),
        throwsArgumentError,
      );
      expect(
        () => VideoFrame.imageFile('/a.png', timestamp: double.nan),
        throwsArgumentError,
      );
      expect(() => Content.videoFrames(const []), throwsArgumentError);
      expect(
        () => Content.videoFrames([VideoFrame.imageFile('/a.png')], fps: 0),
        throwsArgumentError,
      );

      final msg = Message(
        role: Role.user,
        contents: [
          Content.videoFrames([
            VideoFrame.imageBytes(Uint8List.fromList([1, 2]), timestamp: 0.5),
            VideoFrame.imageFile('/tmp/f.png'),
            VideoFrame.pixels(Uint8List(12), width: 2, height: 2),
          ], fps: 2.0),
        ],
      );
      final json = messageJson(msg);
      final video = (json['content']! as List).single as Map<String, Object?>;
      expect(video['type'], 'video');
      expect(video['fps'], 2.0);
      final frames = (video['frames']! as List).cast<Map<String, Object?>>();
      expect(frames[0], {
        'blob': base64Encode([1, 2]),
        'timestamp': 0.5,
      });
      expect(frames[1], {'path': '/tmp/f.png'});
      expect(frames[2]['width'], 2);
      expect(frames[2]['height'], 2);
      expect(frames[2]['pixels'], base64Encode(Uint8List(12)));

      expect(
        mediaRefusal(msg.contents, visionLoaded: false, audioLoaded: true),
        isA<UnsupportedError>(),
      );
      expect(
        mediaRefusal(msg.contents, visionLoaded: true, audioLoaded: false),
        isNull,
      );
      expect(
        () => embedderInputOfContents(msg.contents, {
          EmbedderModality.text,
          EmbedderModality.image,
        }),
        throwsArgumentError,
      );
    });
  });

  group(
    'KvCacheType, SessionConfig, minVisionTokensPerImage, nullable backend',
    () {
      test(
        'KvCacheType wire values and EngineConfig defaults to CPU',
        () async {
          expect(KvCacheType.default_.wireValue, 0);
          expect(KvCacheType.int8.wireValue, 1);

          final modelPath = '${tmp.path}/m.litertlm';
          File(modelPath).writeAsBytesSync(
            litertlmContainer([
              (
                type: sectionTfliteModel,
                modelType: 'tf_lite_prefill_decode',
                bytes: Uint8List(4),
              ),
            ]),
          );
          final host = _CapturingHost();
          debugEngineHost = host;
          final engine = await Engine.create(
            EngineConfig(modelPath: modelPath, kvCacheType: KvCacheType.int8),
          );
          expect(engine.backend, const Backend.cpu());
          expect(host.lastBackend, 'cpu');
          expect(host.lastKvCacheType, 1);

          final session = await engine.createSession(
            SessionConfig(maxOutputTokens: 64, applyPromptTemplate: true),
          );
          expect(host.lastSessionSettings?.maxOutputTokens, 64);
          expect(host.lastSessionSettings?.applyPromptTemplate, isTrue);
          await session.close();
          await engine.close();
        },
      );

      test('SessionConfig and EmbeddingEngineConfig validation', () async {
        expect(() => SessionConfig(maxOutputTokens: 0), throwsArgumentError);
        expect(
          () => EmbeddingEngineConfig(
            modelPath: '/m.litertlm',
            minVisionTokensPerImage: 0,
          ),
          throwsArgumentError,
        );
        expect(
          () => EmbeddingEngineConfig(
            modelPath: '/m.litertlm',
            visionTokensPerImage: 70,
            minVisionTokensPerImage: 140,
          ),
          throwsArgumentError,
        );
        expect(
          () => EmbeddingEngineConfig(
            modelPath: '/m.litertlm',
            minVisionTokensPerImage: 200,
          ),
          throwsArgumentError,
        );
        expect(
          () =>
              VideoFrame.pixels(Uint8List(0), width: 1 << 32, height: 1 << 32),
          throwsArgumentError,
        );

        final modelPath = '${tmp.path}/eg2.litertlm';
        File(modelPath).writeAsBytesSync(litertlmContainer(const []));
        final cfg = await embedderConfigFor(
          EmbeddingEngineConfig(
            modelPath: modelPath,
            cacheDir: tmp.path,
            visionTokensPerImage: 140,
            minVisionTokensPerImage: 70,
          ),
        );
        expect(cfg.npuTarget, isNull);
        expect(cfg.gpu, isFalse);
        expect(cfg.minVisionTokensPerImage, 70);
      });
    },
  );

  group('LlmBenchmarkResult.initToFirstTokenTime and speculative guard', () {
    test(
      'maps initToFirstTokenSeconds and enforces 0/0 for speculative',
      () async {
        final host = _CapturingHost();
        debugEngineHost = host;
        final modelPath = '${tmp.path}/b.litertlm';
        File(modelPath).writeAsBytesSync(
          litertlmContainer([
            (
              type: sectionTfliteModel,
              modelType: 'tf_lite_prefill_decode',
              bytes: Uint8List(4),
            ),
          ]),
        );
        final engine = await Engine.create(EngineConfig(modelPath: modelPath));
        final result = llmBenchmarkResultOf(
          (
            initSeconds: 1.0,
            timeToFirstTokenSeconds: 0.2,
            initToFirstTokenSeconds: 1.35,
            prefill: [(tokens: 16, tokensPerSecond: 100.0)],
            decode: [(tokens: 8, tokensPerSecond: 50.0)],
            maxNumTokens: 2048,
          ),
          createTime: const Duration(milliseconds: 900),
          engine: engine,
        );
        expect(result.initToFirstTokenTime, const Duration(milliseconds: 1350));
        await engine.close();

        await expectLater(
          benchmark(
            modelPath: modelPath,
            backend: const Backend.cpu(),
            prefillTokens: 16,
            decodeTokens: 16,
            speculativeDecoding: SpeculativeDecodingConfig(
              mode: SpeculativeDecodingMode.on,
            ),
          ),
          throwsArgumentError,
        );
        await expectLater(
          benchmark(
            modelPath: modelPath,
            backend: const Backend.cpu(),
            prefillTokens: 0,
            decodeTokens: 8,
            speculativeDecoding: SpeculativeDecodingConfig(
              mode: SpeculativeDecodingMode.adaptive,
            ),
          ),
          throwsArgumentError,
        );
      },
    );
  });
}
