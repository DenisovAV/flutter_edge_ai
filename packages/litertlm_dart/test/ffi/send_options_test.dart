// A message's options on their way to native: through the conversation
// handle to the optional args, the per-send extra_context, and the release
// gate that holds the C functions the options call.
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:litertlm_dart/bindings.dart'
    show
        LiteRtLmBindings,
        LiteRtLmConversation,
        LiteRtLmConversationOptionalArgs,
        LiteRtLmThinkingConfig;
import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart'
    show resolveThinkingTokenBudget;
import 'package:test/test.dart';

import '../fake_bindings_fixture.dart';

void main() {
  test("a handle's send hands its options to the optional args", () async {
    final client = LiteRtLmFfiClient();
    final conv = Pointer<LiteRtLmConversation>.fromAddress(0x7100);
    client
      ..registerLiveForTest(conv)
      ..structuredSendForTest = (c, _) {
        final send = client.newTurnForTest(c);
        Future.microtask(send.finished);
        return send;
      };
    final handle = LiteRtLmConversationHandle.forTest(
      client,
      conversation: conv,
    );
    final options = SendOptions(
      repetitionPenalty: RepetitionPenaltyConfig(repetitionPenalty: 1.1),
      suppressTokens: const [1],
      thinkingTokenBudget: 32,
    );
    await handle.chatRawMessage('{"role":"user"}', options: options).toList();
    expect(client.lastSendOptionsForTest, same(options));
  });

  test('an unconstrained send goes without the conversation\'s response '
      'format; any other send carries it', () async {
    // What native's set_constraint is handed; the seam stands in for the
    // send, the bindings for the optional args' setter.
    final installed = <String>[];
    final setConstraint =
        NativeCallable<
          UnsignedInt Function(
            Pointer<LiteRtLmConversationOptionalArgs>,
            UnsignedInt,
            Pointer<Char>,
          )
        >.isolateLocal((
          Pointer<LiteRtLmConversationOptionalArgs> _,
          int _,
          Pointer<Char> schema,
        ) {
          installed.add(schema.cast<Utf8>().toDartString());
          return 0;
        }, exceptionalReturn: 1);
    final lastError = NativeCallable<Pointer<Char> Function()>.isolateLocal(
      () => nullptr,
    );
    addTearDown(() {
      setConstraint.close();
      lastError.close();
    });
    final symbols = <String, Pointer<Void>>{
      'litert_lm_conversation_optional_args_set_constraint': setConstraint
          .nativeFunction
          .cast(),
      'litert_lm_get_last_error_message': lastError.nativeFunction.cast(),
    };
    final client = LiteRtLmFfiClient()
      ..bindingsForTest = LiteRtLmBindings.fromLookup(
        <T extends NativeType>(String name) => symbols[name]!.cast<T>(),
      );
    final conv = Pointer<LiteRtLmConversation>.fromAddress(0x7200);
    final schemas = <String?>[];
    client
      ..registerLiveForTest(conv)
      ..structuredSendForTest = (c, schema) {
        schemas.add(schema);
        final send = client.newTurnForTest(c);
        Future.microtask(send.finished);
        return send;
      };
    final handle = LiteRtLmConversationHandle.forTest(
      client,
      conversation: conv,
      jsonSchema: '{"type":"object"}',
    );
    await handle
        .chatRawMessage(
          '{"role":"user"}',
          options: const SendOptions(unconstrained: true),
        )
        .toList();
    await handle.chatRawMessage('{"role":"tool"}').toList();
    expect(schemas, [null, '{"type":"object"}']);
    expect(installed, ['{"type":"object"}']);
  });

  test('the per-send extra_context keeps the thinking switch on top', () {
    expect(jsonDecode(sendExtraContext(true, null)), thinkingContext(true));
    expect(jsonDecode(sendExtraContext(false, const {'a': 1})), {
      'a': 1,
      ...thinkingContext(false),
    });
    // A template variable cannot turn thinking on behind the caller's back.
    final key = thinkingContext(false).keys.first;
    expect(
      jsonDecode(sendExtraContext(false, {key: true}))[key],
      thinkingContext(false)[key],
    );
  });

  test('the release gate lists every C function the options call', () {
    final sources = [
      File('lib/src/ffi/send_options.dart').readAsStringSync(),
      File('lib/src/ffi/litert_lm_client.dart').readAsStringSync(),
      File('lib/src/ffi/session_ffi.dart').readAsStringSync(),
    ].join('\n');
    const optionCalls = {
      'repetition_penalty',
      'no_repeat_ngram',
      'suppress_tokens',
      'speculative_decoding_config',
      'engine_settings_set_num_threads',
      'engine_settings_set_selected_signatures',
      'conversation_config_set_extra_context',
      'optional_args_set_tool_choice',
      'optional_args_set_max_output_tokens',
      'optional_args_set_visual_token_budget',
      'conversation_config_set_prompt_template',
      'conversation_config_set_stream_tool_calls',
      'engine_settings_set_max_vision_tokens_per_image',
      'conversation_clone',
      'conversation_render_',
      'conversation_get_token_count',
    };
    final called = {
      for (final m in RegExp(r'b\.(litert_lm_[a-z_]+)\b').allMatches(sources))
        if (optionCalls.any(m.group(1)!.contains)) m.group(1)!,
    };
    final gate = File(
      'native/litert_lm/check_embedding_exports.py',
    ).readAsStringSync();
    final listed = RegExp(
      r'OPTION_SYMBOLS = \[(.*?)\]',
      dotAll: true,
    ).firstMatch(gate)!.group(1)!;
    expect({
      for (final m in RegExp(r'"(litert_lm_[a-z_]+)"').allMatches(listed))
        m.group(1)!,
    }, called);
  });

  test('the release gate lists every C function the Session API calls', () {
    final session = File('lib/src/ffi/session_ffi.dart').readAsStringSync();
    final client = File('lib/src/ffi/litert_lm_client.dart').readAsStringSync();
    final called = {
      for (final m in RegExp(r'\.(litert_lm_[a-z_]+)\b').allMatches(session))
        m.group(1)!,
      // The client's own session calls: the cancel and the delete.
      for (final m in RegExp(
        r'\.(litert_lm_session_(?:cancel_process|delete))\(',
      ).allMatches(client))
        m.group(1)!,
    };
    final gate = File(
      'native/litert_lm/check_embedding_exports.py',
    ).readAsStringSync();
    final listed = RegExp(
      r'SESSION_SYMBOLS = \[(.*?)\]',
      dotAll: true,
    ).firstMatch(gate)!.group(1)!;
    expect({
      for (final m in RegExp(r'"(litert_lm_[a-z_]+)"').allMatches(listed))
        m.group(1)!,
    }, called);
  });

  test('a thinking budget is set on a send that thinks, through a config the '
      'send owns; no budget or no thinking touches nothing, a refused setter still '
      'deletes it', () {
    final calls = <String>[];
    final config = calloc<Int64>();
    addTearDown(() => calloc.free(config));
    final b = fakeBindings({
      'litert_lm_thinking_config_create': keepCallable(
        NativeCallable<
          UnsignedInt Function(Pointer<Pointer<LiteRtLmThinkingConfig>>)
        >.isolateLocal((Pointer<Pointer<LiteRtLmThinkingConfig>> out) {
          calls.add('create');
          out.value = config.cast();
          return 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_thinking_config_set_enable_thinking': keepCallable(
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmThinkingConfig>, Bool)
        >.isolateLocal((Pointer<LiteRtLmThinkingConfig> _, bool on) {
          calls.add('enable($on)');
          return 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_thinking_config_set_thinking_token_budget': keepCallable(
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmThinkingConfig>, Int)
        >.isolateLocal((Pointer<LiteRtLmThinkingConfig> _, int budget) {
          calls.add('budget($budget)');
          return budget == 13 ? 1 : 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_get_last_error_message': keepCallable(
        NativeCallable<Pointer<Char> Function()>.isolateLocal(
          () => nullptr.cast<Char>(),
        ),
      ),
      'litert_lm_conversation_optional_args_set_thinking_config': keepCallable(
        NativeCallable<
          UnsignedInt Function(
            Pointer<LiteRtLmConversationOptionalArgs>,
            Pointer<LiteRtLmThinkingConfig>,
          )
        >.isolateLocal((
          Pointer<LiteRtLmConversationOptionalArgs> _,
          Pointer<LiteRtLmThinkingConfig> c,
        ) {
          calls.add('set(${c == config.cast() ? 'config' : c.address})');
          return 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_thinking_config_delete': keepCallable(
        NativeCallable<
          Void Function(Pointer<LiteRtLmThinkingConfig>)
        >.isolateLocal(
          (Pointer<LiteRtLmThinkingConfig> _) => calls.add('delete'),
        ),
      ),
    });
    final args = Pointer<LiteRtLmConversationOptionalArgs>.fromAddress(0x40);
    applyThinkingTokenBudget(b, args, thinking: true, budget: 32);
    expect(calls, [
      'create',
      'enable(true)',
      'budget(32)',
      'set(config)',
      'delete',
    ]);
    calls.clear();
    applyThinkingTokenBudget(b, args, thinking: true, budget: null);
    applyThinkingTokenBudget(b, args, thinking: false, budget: 32);
    expect(calls, isEmpty);
    // A refused setter throws, and the config is still deleted.
    expect(
      () => applyThinkingTokenBudget(b, args, thinking: true, budget: 13),
      throwsA(anything),
    );
    expect(calls, ['create', 'enable(true)', 'budget(13)', 'delete']);
  });

  test("a message's thinking budget wins over the engine's; the engine's goes "
      'with a message that sets none, and none with neither', () {
    expect(resolveThinkingTokenBudget(message: 16, engine: 64), 16);
    expect(resolveThinkingTokenBudget(message: 16, engine: null), 16);
    expect(resolveThinkingTokenBudget(message: null, engine: 64), 64);
    expect(resolveThinkingTokenBudget(message: null, engine: null), isNull);
  });
}
