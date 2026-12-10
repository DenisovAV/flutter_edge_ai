import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_executortorch/flutter_edge_ai_executortorch.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a single user turn renders the open assistant header', () {
    final prompt = renderLlamaChatTemplate([
      Message(text: 'hello', isUser: true),
    ]);
    expect(
      prompt,
      '<|begin_of_text|>'
      '<|start_header_id|>user<|end_header_id|>\n\nhello<|eot_id|>'
      '<|start_header_id|>assistant<|end_header_id|>\n\n',
    );
  });

  test('the system instruction takes the system header before history', () {
    final prompt = renderLlamaChatTemplate(
      [Message(text: 'hi', isUser: true)],
      systemInstruction: 'You are helpful.',
    );
    expect(
      prompt,
      startsWith(
        '<|begin_of_text|>'
        '<|start_header_id|>system<|end_header_id|>\n\n'
        'You are helpful.<|eot_id|>',
      ),
    );
    expect(prompt, contains('user<|end_header_id|>\n\nhi<|eot_id|>'));
  });

  test('a multi-turn history keeps its order and roles', () {
    final prompt = renderLlamaChatTemplate([
      Message(text: 'q1', isUser: true),
      Message(text: 'a1'),
      Message(text: 'q2', isUser: true),
    ]);
    final expected =
        '<|begin_of_text|>'
        '<|start_header_id|>user<|end_header_id|>\n\nq1<|eot_id|>'
        '<|start_header_id|>assistant<|end_header_id|>\n\na1<|eot_id|>'
        '<|start_header_id|>user<|end_header_id|>\n\nq2<|eot_id|>'
        '<|start_header_id|>assistant<|end_header_id|>\n\n';
    expect(prompt, expected);
  });

  test('a system message inside the history takes the system slot', () {
    final prompt = renderLlamaChatTemplate([
      Message(text: 'be brief', type: MessageType.systemInfo),
      Message(text: 'go', isUser: true),
    ]);
    expect(
      prompt,
      '<|begin_of_text|>'
      '<|start_header_id|>system<|end_header_id|>\n\nbe brief<|eot_id|>'
      '<|start_header_id|>user<|end_header_id|>\n\ngo<|eot_id|>'
      '<|start_header_id|>assistant<|end_header_id|>\n\n',
    );
  });

  test('an empty instruction renders no system header', () {
    final prompt = renderLlamaChatTemplate(
      [Message(text: 'x', isUser: true)],
      systemInstruction: '   ',
    );
    expect(prompt, isNot(contains('system')));
  });

  test('estimateTokens rounds characters up by four', () {
    expect(estimateTokens(''), 0);
    expect(estimateTokens('ab'), 1);
    expect(estimateTokens('abcd'), 1);
    expect(estimateTokens('abcde'), 2);
  });
}
