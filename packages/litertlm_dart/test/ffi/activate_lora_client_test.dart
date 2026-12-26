// LiteRtLmFfiClient.activateLora itself, with no native library: the
// conversation create stops at its test seam and the token count at
// conversationTokenCountOff. What it reports as an activation failure (the
// engine refuses that file for good) and what it throws (refused nothing),
// and that its throwaway conversation is deleted on every path.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:ffi';

import 'package:litertlm_dart/bindings.dart'
    show LiteRtLmBindings, LiteRtLmConversation, LiteRtLmConversationConfig;
import 'package:litertlm_dart/internal.dart' show MediaOrder, Sampler;
import 'package:litertlm_dart/internal_io.dart'
    show Constraint, ConversationExtras;
import 'package:litertlm_dart/litertlm_dart.dart' show LiteRtLmNativeException;
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:test/test.dart';

const _sampling = Sampler(temperature: 0, topK: 1, topP: 1, randomSeed: 0);

void main() {
  late List<int> deleted;
  late List<int> counted;
  late List<NativeCallable> callables;

  setUp(() {
    deleted = [];
    counted = [];
    callables = [];
    final previous = conversationTokenCountOff;
    addTearDown(() => conversationTokenCountOff = previous);
    addTearDown(() {
      for (final c in callables) {
        c.close();
      }
    });
  });

  Pointer<Void> keep(NativeCallable callable) {
    callables.add(callable);
    return callable.nativeFunction.cast();
  }

  /// A client whose conversation create returns [create]'s conversation
  /// (a null pointer: LiteRT-LM's refused create).
  LiteRtLmFfiClient client(
    Future<Pointer<LiteRtLmConversation>> Function() create, {
    LiteRtLmFfiClient Function()? make,
  }) {
    final symbols = <String, Pointer<Void>>{
      'litert_lm_get_last_error_message': keep(
        NativeCallable<Pointer<Char> Function()>.isolateLocal(() => nullptr),
      ),
      'litert_lm_conversation_config_set_filter_channel_content_from_kv_cache':
          keep(
            NativeCallable<
              UnsignedInt Function(Pointer<LiteRtLmConversationConfig>, Bool)
            >.isolateLocal(
              (Pointer<LiteRtLmConversationConfig> _, bool _) => 0,
              exceptionalReturn: 1,
            ),
          ),
      'litert_lm_conversation_delete': keep(
        NativeCallable<
          Void Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal(
          (Pointer<LiteRtLmConversation> c) => deleted.add(c.address),
        ),
      ),
      'litert_lm_engine_delete': keep(
        NativeCallable<Void Function(Pointer<Void>)>.isolateLocal(
          (Pointer<Void> _) {},
        ),
      ),
      'litert_lm_conversation_cancel_process': keep(
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal(
          (Pointer<LiteRtLmConversation> _) => 0,
          exceptionalReturn: 1,
        ),
      ),
    };
    final c = (make?.call() ?? LiteRtLmFfiClient())
      ..streamForTest(freeString: (_) {}, destroyProxy: (_) {})
      ..bindingsForTest = LiteRtLmBindings.fromLookup(
        <T extends NativeType>(String name) =>
            (symbols[name] ?? (throw ArgumentError(name))).cast<T>(),
      );
    c.structuredCreateForTest = (_, _) async {
      final conv = await create();
      if (conv != nullptr) c.registerLiveForTest(conv);
      return conv;
    };
    return c;
  }

  Future<Pointer<LiteRtLmConversation>> conversation() async =>
      Pointer.fromAddress(0x7000);

  void countFails(String? failure) => conversationTokenCountOff =
      ({required conversationAddr, required library}) async {
        counted.add(conversationAddr);
        return failure;
      };

  test('a text adapter whose token count fails is an activation failure, '
      'and its conversation is deleted', () async {
    countFails(
      'LiteRtLmCallException: litert_lm_conversation_get_token_count failed '
      'with UNKNOWN: lora.cc:135',
    );
    final failure = await client(
      conversation,
    ).activateLora(loraPath: '/a.tflite', sampling: _sampling);
    expect(
      failure?.error,
      isA<LiteRtLmNativeException>().having(
        (e) => '$e',
        'message',
        contains('lora.cc:135'),
      ),
    );
    expect(counted, [0x7000]);
    await pumpEventQueue();
    expect(deleted, [0x7000]);
  });

  test('a text adapter that counts activated, and its conversation is '
      'deleted', () async {
    countFails(null);
    final failure = await client(
      conversation,
    ).activateLora(loraPath: '/a.tflite', sampling: _sampling);
    expect(failure, isNull);
    expect(counted, [0x7000]);
    await pumpEventQueue();
    expect(deleted, [0x7000]);
  });

  test('a failed create of a text adapter\'s conversation is thrown, not an '
      'activation failure', () async {
    countFails(null);
    await expectLater(
      client(
        () async => throw LiteRtLmNativeException('Failed to create'),
      ).activateLora(loraPath: '/a.tflite', sampling: _sampling),
      throwsA(isA<LiteRtLmNativeException>()),
    );
    expect(counted, isEmpty);
    expect(deleted, isEmpty);
  });

  test('a failed create of an audio adapter\'s conversation is its '
      'activation failure', () async {
    countFails(null);
    final failure = await client(
      () async => throw LiteRtLmNativeException('Failed to create'),
    ).activateLora(audioLoraPath: '/a.tflite', sampling: _sampling);
    expect(failure?.error, isA<LiteRtLmNativeException>());
    expect('${failure?.stack}', isNotEmpty);
    expect(counted, isEmpty);
    expect(deleted, isEmpty);
  });

  test('a create LiteRT-LM refuses (no conversation) is thrown for a text '
      'adapter and returned for an audio one', () async {
    countFails(null);
    await expectLater(
      client(
        () async => nullptr,
      ).activateLora(loraPath: '/a.tflite', sampling: _sampling),
      throwsA(isA<LiteRtLmNativeException>()),
    );
    final failure = await client(
      () async => nullptr,
    ).activateLora(audioLoraPath: '/a.tflite', sampling: _sampling);
    expect(failure?.error, isA<LiteRtLmNativeException>());
    expect(counted, isEmpty);
    expect(deleted, isEmpty);
  });

  test('the throwaway conversation gets the adapter, and nothing that would '
      'prefill it', () async {
    countFails(null);
    final made = <_RecordingClient>[];
    LiteRtLmFfiClient make() => _RecordingClient()..also(made.add);
    await client(
      conversation,
      make: make,
    ).activateLora(loraPath: '/t.tflite', sampling: _sampling);
    await client(
      conversation,
      make: make,
    ).activateLora(audioLoraPath: '/a.tflite', sampling: _sampling);
    expect(made[0].calls, [('/t.tflite', null, null, null, null)]);
    expect(made[1].calls, [(null, '/a.tflite', null, null, null)]);
  });

  test('one adapter at a time', () async {
    final c = client(conversation);
    await expectLater(
      c.activateLora(sampling: _sampling),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      c.activateLora(
        loraPath: '/t.tflite',
        audioLoraPath: '/a.tflite',
        sampling: _sampling,
      ),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('an audio adapter is activated by the create alone, and its '
      'conversation is deleted', () async {
    countFails('unexpected');
    final failure = await client(
      conversation,
    ).activateLora(audioLoraPath: '/a.tflite', sampling: _sampling);
    expect(failure, isNull);
    expect(counted, isEmpty);
    await pumpEventQueue();
    expect(deleted, [0x7000]);
  });

  for (final failing in [true, false]) {
    test(
      'a throwaway conversation that cannot be closed is printed and '
      'keeps the outcome (activation ${failing ? 'failed' : 'ok'})',
      () async {
        countFails(failing ? 'lora.cc:135' : null);
        final printed = <String>[];
        final failure = await runZoned(
          () => client(
            conversation,
            make: _ThrowingCloseClient.new,
          ).activateLora(loraPath: '/t.tflite', sampling: _sampling),
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, line) => printed.add(line),
          ),
        );
        expect(failure == null, !failing);
        expect(printed, [
          allOf(
            contains('WARNING'),
            contains('/t.tflite'),
            contains('close failed'),
          ),
        ]);
      },
    );
  }

  test('a client that never loaded libLiteRtLm has no engine: nothing is '
      'activated and no conversation is created', () async {
    final c = _CountingClient();
    for (final (lora, audio) in [('/a.tflite', null), (null, '/b.tflite')]) {
      expect(
        await c.activateLora(
          loraPath: lora,
          audioLoraPath: audio,
          sampling: _sampling,
        ),
        isNull,
      );
    }
    expect(c.creates, 0);
    // The one-adapter check still comes first.
    expect(() => c.activateLora(sampling: _sampling), throwsArgumentError);
  });

  test('a client that loaded libLiteRtLm and was shut down still creates '
      'the throwaway conversation, which throws', () async {
    countFails(null);
    final c = client(conversation);
    await c.shutdown();
    // The real create from here on: the seam above skips its engine check.
    c.structuredCreateForTest = null;
    await expectLater(
      c.activateLora(loraPath: '/a.tflite', sampling: _sampling),
      throwsStateError,
    );
    expect(counted, isEmpty);
  });
}

extension<T> on T {
  void also(void Function(T) f) => f(this);
}

/// Records what each throwaway conversation is created with.
final class _RecordingClient extends LiteRtLmFfiClient {
  final calls = <(String?, String?, String?, String?, String?)>[];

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
  }) {
    calls.add((
      extras.loraPath,
      extras.audioLoraPath,
      systemMessage,
      toolsJson,
      messagesJson,
    ));
    return super.createConversationHandle(
      systemMessage: systemMessage,
      toolsJson: toolsJson,
      messagesJson: messagesJson,
      sampling: sampling,
      samplingExplicit: samplingExplicit,
      maxOutputTokens: maxOutputTokens,
      multimodalOrder: multimodalOrder,
      constraint: constraint,
      extras: extras,
      filterChannelContent: filterChannelContent,
    );
  }
}

/// A client that never loaded libLiteRtLm, counting conversation creates.
final class _CountingClient extends LiteRtLmFfiClient {
  int creates = 0;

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
    creates++;
    throw StateError('no native engine');
  }
}

/// A client whose throwaway conversation fails to close.
final class _ThrowingCloseClient extends LiteRtLmFfiClient {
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
    final conv = Pointer<LiteRtLmConversation>.fromAddress(0x7000);
    registerLiveForTest(conv);
    return _ThrowingCloseHandle(this, conv);
  }
}

final class _ThrowingCloseHandle extends LiteRtLmConversationHandle {
  _ThrowingCloseHandle(super.client, Pointer<LiteRtLmConversation> conv)
    : super.forTest(conversation: conv);

  @override
  Future<void> close() async => throw StateError('close failed');
}
