import 'package:litertlm_dart/src/runtime/preserve_thinking.dart';
import 'package:litertlm_dart/src/runtime/send_options.dart';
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
      expect(withPreserveThinkingDefault(const {'a': 1}, template: _lfm230), {
        'preserve_thinking': true,
        'a': 1,
      });
    });

    test("keeps the caller's value, false included", () {
      for (final value in [false, true, 'x', null]) {
        expect(
          withPreserveThinkingDefault({
            'preserve_thinking': value,
          }, template: _lfm230),
          {'preserve_thinking': value},
        );
      }
    });

    test('adds nothing where the template does not read it', () {
      const extra = {'a': 1};
      expect(
        withPreserveThinkingDefault(extra, template: _keepPast),
        same(extra),
      );
      expect(withPreserveThinkingDefault(const {}, template: null), isEmpty);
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
}
