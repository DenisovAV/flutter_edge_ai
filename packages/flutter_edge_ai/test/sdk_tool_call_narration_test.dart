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
    'not JSON: nothing': ('<|tool_call>call:f{}<tool_call|>', ''),
  };

  for (final MapEntry(key: name, value: (raw, narration)) in cases.entries) {
    test(name, () => expect(toolCallNarrationOf(raw), narration));
  }
}
