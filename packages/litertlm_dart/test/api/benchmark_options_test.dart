// benchmark()'s Kotlin options on the VM: loraConfig reaches the benchmark
// conversation's session config and repetitionPenaltyConfig the message's
// send. A fake EngineHost stands in for the native engine create and a fake
// client for the conversation; the run itself then fails reading a native
// record that is not there, after both have been handed over.
@TestOn('vm')
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:litertlm_dart/bindings.dart' show LiteRtLmConversation;
import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:test/test.dart';

import '../fake_engine_host_fixture.dart';
import '../litertlm_container_fixture.dart';

/// Keeps the extras of each conversation it creates and the options of each
/// send, which completes at once.
class _Client extends LiteRtLmFfiClient {
  final extras = <ConversationExtras>[];
  var _next = 0x7300;

  @override
  BundleSampler get bundleSampler => const BundleSampler();

  /// No native engine behind it, so nothing to activate.
  @override
  Future<({LiteRtLmNativeException error, StackTrace stack})?> activateLora({
    String? loraPath,
    String? audioLoraPath,
    required Sampler sampling,
  }) async => null;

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
    this.extras.add(extras);
    final conversation = Pointer<LiteRtLmConversation>.fromAddress(
      _next += 0x10,
    );
    registerLiveForTest(conversation);
    structuredSendForTest = (c, _) {
      final send = newTurnForTest(c);
      Future.microtask(send.finished);
      return send;
    };
    return LiteRtLmConversationHandle.forTest(this, conversation: conversation);
  }
}

/// A `.litertlm` whose main model's `decode` signature takes a LoRA input.
Uint8List _loraBundle() => litertlmContainer([
  (
    type: sectionTfliteModel,
    modelType: 'tf_lite_prefill_decode',
    bytes: buildFlatBuffer(
      FbTable({
        0: FbU32(3),
        7: FbTables([
          FbTable({
            0: FbTables([
              FbTable({
                0: FbString('lora_atten_q_a_prime_weight_0'),
                1: FbU32(0),
              }),
            ]),
            2: FbString('decode'),
            4: FbU32(0),
          }),
        ]),
      }),
    ),
  ),
]);

void main() {
  late Directory dir;
  late _Client client;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('benchmark_options');
    client = _Client();
    debugEngineHost = FakeEngineHost(client: client);
  });
  tearDown(() {
    debugEngineHost = null;
    dir.deleteSync(recursive: true);
  });

  test('loraConfig reaches the conversation and repetitionPenaltyConfig the '
      'send', () async {
    final model = (File(
      '${dir.path}/m.litertlm',
    )..writeAsBytesSync(_loraBundle())).path;
    final adapter = (File('${dir.path}/a.tflite')..writeAsBytesSync([0])).path;
    final penalty = RepetitionPenaltyConfig(repetitionPenalty: 1.2);
    await expectLater(
      benchmark(
        modelPath: model,
        backend: const Backend.cpu(),
        loraConfig: LoraConfig(loraPath: adapter),
        repetitionPenaltyConfig: penalty,
      ),
      throwsA(anything),
      reason: 'no native benchmark record behind the fake',
    );
    expect(client.extras.single.loraPath, adapter);
    expect(client.lastSendOptionsForTest?.repetitionPenalty, same(penalty));
  });

  test('without them: no LoRA, no penalty', () async {
    final model = (File(
      '${dir.path}/m.litertlm',
    )..writeAsBytesSync(_loraBundle())).path;
    await expectLater(
      benchmark(modelPath: model, backend: const Backend.cpu()),
      throwsA(anything),
    );
    expect(client.extras.single.loraPath, isNull);
    expect(client.lastSendOptionsForTest?.repetitionPenalty, isNull);
  });

  test(
    'maps initToFirstTokenSeconds and enforces 0/0 for speculative',
    () async {
      final modelPath = '${dir.path}/b.litertlm';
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
}
