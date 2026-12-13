import 'package:flutter_edge_ai/src/parsing/sdk_response_parser.dart';
import 'package:flutter_test/flutter_test.dart';

/// `toolCallNarrationOf`: the text a LiteRT-LM raw response carries up to its
/// last `tool_calls` object, which the chat records as the call's narration.
void main() {
  String text(String t) =>
      '{"role":"assistant","content":[{"type":"text","text":"$t"}]}';
  const call =
      '{"role":"assistant","tool_calls":[{"type":"function","function":'
      '{"name":"f","arguments":{}}}]}';

  final cases = <String, (String raw, String narration)>{
    'text chunks before the call': (
      '${text('Let me ')}${text('check.')}$call',
      'Let me check.',
    ),
    'a string content (the web runtime)': (
      '{"role":"assistant","content":"Let me check."}$call',
      'Let me check.',
    ),
    'text after the last call is left out': (
      '${text('Before.')}$call${text('After.')}',
      'Before.',
    ),
    'text between two calls is kept': (
      '${text('A.')}$call${text('B.')}$call',
      'A.B.',
    ),
    'text a call chunk carries itself is kept': (
      '{"role":"assistant","content":[{"type":"text","text":"Sure."}],'
          '"tool_calls":[{"type":"function","function":{"name":"f",'
          '"arguments":{}}}]}',
      'Sure.',
    ),
    'reasoning on a channel and non-text parts are left out': (
      '{"role":"assistant","channels":{"thought":"hmm"}}'
          '{"role":"assistant","content":[{"type":"image","url":"x"},'
          '{"type":"text","text":"Ok."}]}$call',
      'Ok.',
    ),
    'no call: nothing': ('${text('Just text.')}', ''),
    'an empty tool_calls list is no call': (
      '${text('Hi.')}{"role":"assistant","tool_calls":[]}',
      '',
    ),
    'raw tokens with no prose: nothing': (
      '<|tool_call>call:f{}<tool_call|>',
      '',
    ),
    'a call in the content list: the text parts before it': (
      '{"role":"assistant","content":[{"type":"text","text":"Sure."},'
          '{"type":"tool_call","tool_call":{"type":"function","function":'
          '{"name":"f","arguments":{}}}},{"type":"text","text":"After."}]}',
      'Sure.',
    ),
    'raw Gemma 4 call tokens in the text: the prose before them': (
      '{"role":"assistant","content":"Let me check.<|tool_call>call:f{}'
          '<tool_call|>"}',
      'Let me check.',
    ),
    'raw FunctionGemma call tokens: the prose before them': (
      '{"role":"assistant","content":"Let me check.<start_function_call>'
          'call:f{}<end_function_call>"}',
      'Let me check.',
    ),
    'raw call tokens that are not JSON: the prose before them': (
      'Let me check.<|tool_call>call:f{}<tool_call|>',
      'Let me check.',
    ),
  };

  for (final MapEntry(key: name, value: (raw, narration)) in cases.entries) {
    test(name, () => expect(toolCallNarrationOf(raw), narration));
  }

  group('toolCallsRawForHistory leaves the prose out of the call text', () {
    test('a call in the content list keeps the call parts only', () {
      expect(
        toolCallsRawForHistory(
          '{"role":"assistant","content":[{"type":"text","text":"Sure."},'
          '{"type":"tool_call","tool_call":{"type":"function","function":'
          '{"name":"f","arguments":{"a":"<|\\"|>x<|\\"|>"}}}}]}',
        ),
        '{"role":"assistant","content":[{"type":"tool_call","tool_call":'
        '{"type":"function","function":{"name":"f","arguments":{"a":"x"}}}}]}',
      );
    });

    test('raw call tokens keep the text from the first call token', () {
      expect(
        toolCallsRawForHistory(
          '{"role":"assistant","content":"Let me check.<|tool_call>call:f{}'
          '<tool_call|>"}',
        ),
        '{"role":"assistant","content":"<|tool_call>call:f{}<tool_call|>"}',
      );
      expect(
        toolCallsRawForHistory('Let me check.<|tool_call>call:f{}<tool_call|>'),
        '<|tool_call>call:f{}<tool_call|>',
      );
      expect(
        toolCallsRawForHistory(
          '{"role":"assistant","content":"Ok.<start_function_call>call:f{}'
          '<end_function_call>"}',
        ),
        '{"role":"assistant","content":"<start_function_call>call:f{}'
        '<end_function_call>"}',
      );
    });
  });
}
