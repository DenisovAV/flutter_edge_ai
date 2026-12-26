import 'dart:convert' show jsonDecode;
import 'dart:ffi';

import 'package:litertlm_dart/bindings.dart'
    show LiteRtLmBindings, LiteRtLmConversationConfig;
import 'package:litertlm_dart/internal.dart' show MediaOrder, Sampler;
import 'package:litertlm_dart/src/bundle/litertlm_bundle_sampler.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:litertlm_dart/src/runtime/preserve_thinking.dart';
import 'package:litertlm_dart/src/runtime/send_options.dart';
import 'package:litertlm_dart/src/runtime/types.dart' show BundleSampler;
import 'package:test/test.dart';

// The lines of litert-community's LFM2.5-230M template that read the
// variable (LFM2.5-230M_int4.litertlm, revision 58f0603b).
const _lfm230 = '''
{{- bos_token -}}
{%- set preserve_thinking = preserve_thinking | default(false) -%}
{%- for message in messages -%}
    {%- if thinking and (preserve_thinking or loop.index0 > ns.last_user_index) -%}
        {{- "<think>" + thinking + "</think>" -}}
    {%- endif -%}
{%- endfor -%}
''';

// LFM2.5-1.2B-Thinking's switch: another variable, not prefix-breaking.
const _keepPast = '''
{%- set keep_past_thinking = keep_past_thinking | default(false) -%}
{{- message.content -}}
''';

// LiteRT-LM v0.21.0's models/qwen4/chat_template.jinja reads the variable
// too, and wants it false where native filters thoughts out of the KV cache
// (models/qwen4/README.md).
const _qwen4 = '''
{#- `preserve_thinking=false` drops the reasoning of every past assistant turn. -#}
{%- set preserve = preserve_thinking | default(false) -%}
''';

void main() {
  group('templateReadsPreserveThinking', () {
    test('a template that reads the variable', () {
      expect(templateReadsPreserveThinking(_lfm230), isTrue);
      expect(templateReadsPreserveThinking('{{ preserve_thinking }}'), isTrue);
      expect(
        templateReadsPreserveThinking(
          '{% if preserve_thinking is true %}x'
          '{% endif %}',
        ),
        isTrue,
      );
    });

    test('a template that does not', () {
      expect(templateReadsPreserveThinking(_keepPast), isFalse);
      expect(templateReadsPreserveThinking(null), isFalse);
      expect(templateReadsPreserveThinking(''), isFalse);
    });

    test('a name only in a comment does not count', () {
      expect(
        templateReadsPreserveThinking(
          '{# preserve_thinking is read by Qwen3.6 #}{{ content }}',
        ),
        isFalse,
      );
      expect(
        templateReadsPreserveThinking('{#-\n preserve_thinking\n-#}x'),
        isFalse,
      );
    });

    test('another name containing it, or an attribute, does not count', () {
      expect(
        templateReadsPreserveThinking('{{ my_preserve_thinking }}'),
        isFalse,
      );
      expect(
        templateReadsPreserveThinking('{{ preserve_thinking_x }}'),
        isFalse,
      );
      expect(
        templateReadsPreserveThinking('{{ message.preserve_thinking }}'),
        isFalse,
      );
    });
  });

  group('withPreserveThinkingDefault', () {
    test('adds true when the template reads it and the caller set nothing', () {
      expect(
        withPreserveThinkingDefault(
          const {'a': 1},
          template: _lfm230,
          filterChannelContent: false,
        ),
        {'preserve_thinking': true, 'a': 1},
      );
    });

    test("keeps the caller's value, false included", () {
      for (final value in [false, true, 'x', null]) {
        expect(
          withPreserveThinkingDefault(
            {'preserve_thinking': value},
            template: _lfm230,
            filterChannelContent: false,
          ),
          {'preserve_thinking': value},
        );
      }
    });

    test('adds nothing where the template does not read it', () {
      const extra = {'a': 1};
      expect(
        withPreserveThinkingDefault(
          extra,
          template: _keepPast,
          filterChannelContent: false,
        ),
        same(extra),
      );
      expect(
        withPreserveThinkingDefault(
          const {},
          template: null,
          filterChannelContent: false,
        ),
        isEmpty,
      );
    });
  });

  group('conversationCreateContext decides on the template that renders', () {
    Map<String, Object?> context(
      ConversationExtras extras, {
      String? override,
      String? bundle,
    }) => conversationCreateContext(
      extras,
      templateOverride: override,
      bundleTemplate: bundle,
      filterChannelContent: false,
    );

    test("the bundle's own when nothing replaces it", () {
      expect(context(ConversationExtras.none, bundle: _lfm230), {
        'preserve_thinking': true,
      });
      expect(context(ConversationExtras.none, bundle: _keepPast), isEmpty);
    });

    test("the caller's chatTemplate over the bundle's", () {
      expect(
        context(
          const ConversationExtras(chatTemplate: _lfm230),
          bundle: _keepPast,
        ),
        {'preserve_thinking': true},
      );
      expect(
        context(
          const ConversationExtras(chatTemplate: _keepPast),
          bundle: _lfm230,
        ),
        isEmpty,
      );
    });

    test("the override over the bundle's, the caller's over the override", () {
      expect(
        context(ConversationExtras.none, override: _keepPast, bundle: _lfm230),
        isEmpty,
      );
      expect(
        context(
          const ConversationExtras(chatTemplate: _lfm230),
          override: _keepPast,
          bundle: _keepPast,
        ),
        {'preserve_thinking': true},
      );
    });

    test("an unread bundle adds nothing", () {
      expect(context(const ConversationExtras(extraContext: {'a': 1})), {
        'a': 1,
      });
    });
  });

  group('only where thoughts stay in the KV cache', () {
    test('Qwen4 names the variable', () {
      expect(templateReadsPreserveThinking(_qwen4), isTrue);
    });

    test('nothing is added where native filters thoughts out', () {
      for (final template in [_lfm230, _qwen4]) {
        const extra = {'a': 1};
        expect(
          withPreserveThinkingDefault(
            extra,
            template: template,
            filterChannelContent: true,
          ),
          same(extra),
        );
      }
    });

    test('true is added where native keeps them', () {
      expect(
        withPreserveThinkingDefault(
          const {},
          template: _qwen4,
          filterChannelContent: false,
        ),
        {'preserve_thinking': true},
      );
    });
  });

  group('the client', () {
    const sampling = Sampler(temperature: 0, topK: 1, topP: 1, randomSeed: 0);

    // The only native call on the test create path: turning the channel
    // filter off.
    final setFilter =
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmConversationConfig>, Bool)
        >.isolateLocal(
          (Pointer<LiteRtLmConversationConfig> _, bool _) => 0,
          exceptionalReturn: 1,
        );
    tearDownAll(setFilter.close);

    LiteRtLmFfiClient client(String? bundleTemplate) => LiteRtLmFfiClient()
      ..bindingsForTest = LiteRtLmBindings.fromLookup(
        <T extends NativeType>(String name) =>
            name ==
                'litert_lm_conversation_config_set_filter_channel_content_from_kv_cache'
            ? setFilter.nativeFunction.cast<T>()
            : throw StateError('$name is not called on this path'),
      )
      ..acceptBundleSamplerRead(
        BundleSamplerRead(const BundleSampler(), jinjaTemplate: bundleTemplate),
      )
      ..structuredCreateForTest = (_, _) async => Pointer.fromAddress(0x7000);

    Future<Object?> created(
      LiteRtLmFfiClient c, {
      required bool filterChannelContent,
      ConversationExtras extras = ConversationExtras.none,
    }) async {
      await c.createConversationHandle(
        sampling: sampling,
        samplingExplicit: true,
        multimodalOrder: MediaOrder.imagesAudioText,
        filterChannelContent: filterChannelContent,
        extras: extras,
      );
      final json = c.lastCreateExtraContextForTest;
      return json == null ? const <String, Object?>{} : jsonDecode(json);
    }

    test(
      'creates a conversation on the bundle template with the default',
      () async {
        expect(await created(client(_lfm230), filterChannelContent: false), {
          'preserve_thinking': true,
        });
      },
    );

    test("keeps the caller's value and adds nothing where filtered", () async {
      expect(
        await created(
          client(_lfm230),
          filterChannelContent: false,
          extras: const ConversationExtras(
            extraContext: {'preserve_thinking': false},
          ),
        ),
        {'preserve_thinking': false},
      );
      expect(
        await created(client(_lfm230), filterChannelContent: true),
        isEmpty,
      );
      expect(
        await created(client(_keepPast), filterChannelContent: false),
        isEmpty,
      );
    });

    test("decides on the caller's chatTemplate", () async {
      expect(
        await created(
          client(_keepPast),
          filterChannelContent: false,
          extras: const ConversationExtras(chatTemplate: _lfm230),
        ),
        {'preserve_thinking': true},
      );
    });
  });
}
