import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;

import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/plugin.dart';
import 'package:genkit_flutter_edge_ai/src/converters/request_converter.dart';

void main() {
  group('convertMessages', () {
    test('converts user text message', () async {
      final messages = [
        Message(
          role: Role.user,
          content: [TextPart(text: 'Hello')],
        ),
      ];

      final result = await convertMessages(messages);

      expect(result, hasLength(1));
      expect(result[0].text, 'Hello');
      expect(result[0].isUser, isTrue);
    });

    test('converts model text message', () async {
      final messages = [
        Message(
          role: Role.model,
          content: [TextPart(text: 'Hi there')],
        ),
      ];

      final result = await convertMessages(messages);

      expect(result, hasLength(1));
      expect(result[0].text, 'Hi there');
      expect(result[0].isUser, isFalse);
    });

    test(
      'skips system messages (handled via extractSystemInstruction)',
      () async {
        final messages = [
          Message(
            role: Role.system,
            content: [TextPart(text: 'You are helpful.')],
          ),
          Message(
            role: Role.user,
            content: [TextPart(text: 'Hello')],
          ),
        ];

        final result = await convertMessages(messages);

        expect(result, hasLength(1));
        expect(result[0].text, 'Hello');
        expect(result[0].isUser, isTrue);
      },
    );

    test('skips multiple system messages', () async {
      final messages = [
        Message(
          role: Role.system,
          content: [TextPart(text: 'Rule 1')],
        ),
        Message(
          role: Role.system,
          content: [TextPart(text: 'Rule 2')],
        ),
        Message(
          role: Role.user,
          content: [TextPart(text: 'Hello')],
        ),
      ];

      final result = await convertMessages(messages);

      expect(result, hasLength(1));
      expect(result[0].text, 'Hello');
      expect(result[0].isUser, isTrue);
    });

    test('returns empty list for system-only messages', () async {
      final messages = [
        Message(
          role: Role.system,
          content: [TextPart(text: 'System only')],
        ),
      ];

      final result = await convertMessages(messages);

      expect(result, isEmpty);
    });

    test('converts multi-turn conversation', () async {
      final messages = [
        Message(
          role: Role.user,
          content: [TextPart(text: 'Hi')],
        ),
        Message(
          role: Role.model,
          content: [TextPart(text: 'Hello!')],
        ),
        Message(
          role: Role.user,
          content: [TextPart(text: 'How are you?')],
        ),
      ];

      final result = await convertMessages(messages);

      expect(result, hasLength(3));
      expect(result[0].isUser, isTrue);
      expect(result[1].isUser, isFalse);
      expect(result[2].isUser, isTrue);
    });

    test('handles user message with base64 image', () async {
      final imageData = Uint8List.fromList([0xFF, 0xD8, 0xFF]);
      final base64Data = base64Encode(imageData);
      final dataUrl = 'data:image/jpeg;base64,$base64Data';

      final messages = [
        Message(
          role: Role.user,
          content: [
            TextPart(text: 'Describe this'),
            MediaPart(
              media: Media(url: dataUrl, contentType: 'image/jpeg'),
            ),
          ],
        ),
      ];

      final result = await convertMessages(messages);

      expect(result, hasLength(1));
      expect(result[0].text, 'Describe this');
      expect(result[0].isUser, isTrue);
      expect(result[0].hasImage, isTrue);
    });

    test('handles user message with file:// image', () async {
      final tempDir = Directory.systemTemp.createTempSync('genkit_test_');
      final tempFile = File('${tempDir.path}/test_image.jpg');
      final imageData = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      tempFile.writeAsBytesSync(imageData);

      try {
        final fileUrl = tempFile.uri.toString(); // file:///...
        final messages = [
          Message(
            role: Role.user,
            content: [
              TextPart(text: 'Describe'),
              MediaPart(
                media: Media(url: fileUrl, contentType: 'image/jpeg'),
              ),
            ],
          ),
        ];

        final result = await convertMessages(messages);

        expect(result, hasLength(1));
        expect(result[0].hasImage, isTrue);
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('handles user message with absolute path image', () async {
      final tempDir = Directory.systemTemp.createTempSync('genkit_test_');
      final tempFile = File('${tempDir.path}/test_image.jpg');
      final imageData = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      tempFile.writeAsBytesSync(imageData);

      try {
        final messages = [
          Message(
            role: Role.user,
            content: [
              TextPart(text: 'Describe'),
              MediaPart(
                media: Media(
                  url: tempFile.path, // /tmp/.../test_image.jpg
                  contentType: 'image/jpeg',
                ),
              ),
            ],
          ),
        ];

        final result = await convertMessages(messages);

        expect(result, hasLength(1));
        expect(result[0].hasImage, isTrue);
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('handles tool response message', () async {
      final messages = [
        Message(
          role: Role.tool,
          content: [
            ToolResponsePart(
              toolResponse: ToolResponse(
                name: 'get_weather',
                output: {'temp': '15C'},
              ),
            ),
          ],
        ),
      ];

      final result = await convertMessages(messages);

      expect(result, hasLength(1));
      expect(result[0].type, gemma.MessageType.toolResponse);
    });

    test('a model message with text and tool requests is one tool call '
        'whose narration is the text', () async {
      final result = await convertMessages([
        Message(
          role: Role.model,
          content: [
            TextPart(text: ' Let me check the weather. '),
            ToolRequestPart(
              toolRequest: ToolRequest(
                name: 'get_weather',
                input: {'location': 'Paris'},
              ),
            ),
          ],
        ),
      ]);
      expect(result, hasLength(1));
      expect(result.single.type, gemma.MessageType.toolCall);
      expect(result.single.narration, 'Let me check the weather.');
      expect(result.single.text, isNot(contains('Let me check')));
      expect(result.single.toolCalls.single.name, 'get_weather');
    });

    test('text between tool requests starts another tool call, each with its '
        'own narration', () async {
      ToolRequestPart call(String city) => ToolRequestPart(
        toolRequest: ToolRequest(name: 'get_weather', input: {'city': city}),
      );
      final result = await convertMessages([
        Message(
          role: Role.model,
          content: [
            TextPart(text: 'First Paris.'),
            call('Paris'),
            TextPart(text: 'Then Rome.'),
            call('Rome'),
          ],
        ),
      ]);
      expect(result.map((m) => m.type), [
        gemma.MessageType.toolCall,
        gemma.MessageType.toolCall,
      ]);
      expect(result.map((m) => m.narration), ['First Paris.', 'Then Rome.']);
      expect(result.map((m) => m.toolCalls.single.args['city']), [
        'Paris',
        'Rome',
      ]);
    });

    test('blank text between tool requests keeps one tool call', () async {
      ToolRequestPart call(String city) => ToolRequestPart(
        toolRequest: ToolRequest(name: 'get_weather', input: {'city': city}),
      );
      final result = await convertMessages([
        Message(
          role: Role.model,
          content: [
            call('Paris'),
            TextPart(text: ' \n'),
            call('Rome'),
          ],
        ),
      ]);
      expect(result.single.type, gemma.MessageType.toolCall);
      expect(result.single.toolCalls.map((c) => c.args['city']), [
        'Paris',
        'Rome',
      ]);
    });

    test('text then several tool requests is one tool call', () async {
      final result = await convertMessages([
        Message(
          role: Role.model,
          content: [
            TextPart(text: 'Both cities.'),
            ToolRequestPart(
              toolRequest: ToolRequest(name: 'get_weather', input: {}),
            ),
            ToolRequestPart(
              toolRequest: ToolRequest(name: 'get_time', input: {}),
            ),
            TextPart(text: 'Done.'),
          ],
        ),
      ]);
      expect(result, hasLength(1));
      expect(result.single.narration, 'Both cities.\nDone.');
      expect(result.single.toolCalls.map((c) => c.name), [
        'get_weather',
        'get_time',
      ]);
    });

    test('a tool call without text has no narration', () async {
      final result = await convertMessages([
        Message(
          role: Role.model,
          content: [
            TextPart(text: '  '),
            ToolRequestPart(
              toolRequest: ToolRequest(name: 'get_weather', input: {}),
            ),
          ],
        ),
      ]);
      expect(result.single.narration, isNull);
    });

    test('handles model message with tool request', () async {
      final messages = [
        Message(
          role: Role.model,
          content: [
            ToolRequestPart(
              toolRequest: ToolRequest(
                name: 'get_weather',
                input: {'location': 'Paris'},
              ),
            ),
          ],
        ),
      ];

      final result = await convertMessages(messages);

      expect(result, hasLength(1));
      expect(result[0].type, gemma.MessageType.toolCall);
    });

    test('handles model message with parallel tool requests', () async {
      final messages = [
        Message(
          role: Role.model,
          content: [
            ToolRequestPart(
              toolRequest: ToolRequest(
                name: 'get_weather',
                input: {'location': 'Paris'},
              ),
            ),
            ToolRequestPart(
              toolRequest: ToolRequest(
                name: 'get_time',
                input: {'timezone': 'CET'},
              ),
            ),
          ],
        ),
      ];

      final result = await convertMessages(messages);

      expect(result, hasLength(1));
      expect(result[0].type, gemma.MessageType.toolCall);
      // Verify the JSON contains both calls as an array.
      final decoded = jsonDecode(result[0].text);
      expect(decoded, isList);
      expect(decoded, hasLength(2));
      expect(decoded[0]['name'], 'get_weather');
      expect(decoded[1]['name'], 'get_time');
    });

    test('an empty ref is no id, on the call and on its result', () async {
      final result = await convertMessages([
        Message(
          role: Role.model,
          content: [
            ToolRequestPart(
              toolRequest: ToolRequest(ref: '', name: 'ping', input: {}),
            ),
          ],
        ),
        Message(
          role: Role.tool,
          content: [
            ToolResponsePart(
              toolResponse: ToolResponse(ref: '', name: 'ping', output: 'ok'),
            ),
          ],
        ),
      ]);

      expect(result[0].toolCalls.single.id, isNull);
      expect(result[1].toolCallId, isNull);
    });

    test('carries refs as call ids and as the ids results answer', () async {
      final messages = [
        Message(
          role: Role.model,
          content: [
            ToolRequestPart(
              toolRequest: ToolRequest(
                ref: 'r1',
                name: 'get_weather',
                input: {'location': 'Paris'},
              ),
            ),
            ToolRequestPart(toolRequest: ToolRequest(name: 'get_time')),
          ],
        ),
        Message(
          role: Role.tool,
          content: [
            ToolResponsePart(
              toolResponse: ToolResponse(
                ref: 'r1',
                name: 'get_weather',
                output: {'temp': '15C'},
              ),
            ),
            ToolResponsePart(
              toolResponse: ToolResponse(name: 'get_time', output: 'noon'),
            ),
          ],
        ),
      ];

      final result = await convertMessages(messages);

      expect(result[0].toolCalls, const [
        gemma.FunctionCallResponse(
          name: 'get_weather',
          args: {'location': 'Paris'},
          id: 'r1',
        ),
        gemma.FunctionCallResponse(name: 'get_time', args: {}),
      ]);
      // The text is what it always was, for engines that replay it.
      expect(jsonDecode(result[0].text), [
        {
          'name': 'get_weather',
          'parameters': {'location': 'Paris'},
        },
        {'name': 'get_time', 'parameters': null},
      ]);
      expect(result[1].toolCallId, 'r1');
      expect(result[2].toolCallId, isNull);
    });

    test(
      'an input that is not an object leaves the turn to its text',
      () async {
        // All the calls or none: the calls must not disagree with the text.
        final result = await convertMessages([
          Message(
            role: Role.model,
            content: [
              ToolRequestPart(
                toolRequest: ToolRequest(ref: 'r0', name: 'ping', input: {}),
              ),
              ToolRequestPart(
                toolRequest: ToolRequest(ref: 'r1', name: 'echo', input: 'hi'),
              ),
            ],
          ),
        ]);

        expect(result.single.toolCalls, isEmpty);
        expect(jsonDecode(result.single.text), [
          {'name': 'ping', 'parameters': {}},
          {'name': 'echo', 'parameters': 'hi'},
        ]);
      },
    );

    test('handles empty message list', () async {
      final result = await convertMessages([]);
      expect(result, isEmpty);
    });

    test('concatenates multiple text parts', () async {
      final messages = [
        Message(
          role: Role.user,
          content: [
            TextPart(text: 'Part 1'),
            TextPart(text: 'Part 2'),
          ],
        ),
      ];

      final result = await convertMessages(messages);

      expect(result, hasLength(1));
      expect(result[0].text, 'Part 1\nPart 2');
    });
  });

  group('extractSystemInstruction', () {
    test('extracts single system message', () {
      final messages = [
        Message(
          role: Role.system,
          content: [TextPart(text: 'You are helpful.')],
        ),
        Message(
          role: Role.user,
          content: [TextPart(text: 'Hello')],
        ),
      ];

      expect(extractSystemInstruction(messages), 'You are helpful.');
    });

    test('concatenates multiple system messages', () {
      final messages = [
        Message(
          role: Role.system,
          content: [TextPart(text: 'Rule 1')],
        ),
        Message(
          role: Role.system,
          content: [TextPart(text: 'Rule 2')],
        ),
        Message(
          role: Role.user,
          content: [TextPart(text: 'Hello')],
        ),
      ];

      expect(extractSystemInstruction(messages), 'Rule 1\nRule 2');
    });

    test('returns null when no system messages', () {
      final messages = [
        Message(
          role: Role.user,
          content: [TextPart(text: 'Hello')],
        ),
      ];

      expect(extractSystemInstruction(messages), isNull);
    });

    test('returns null for empty messages', () {
      expect(extractSystemInstruction([]), isNull);
    });

    test('throws on system message with non-text parts only', () {
      final messages = [
        Message(
          role: Role.system,
          content: [
            MediaPart(
              media: Media(
                url: 'data:image/png;base64,iVBOR',
                contentType: 'image/png',
              ),
            ),
          ],
        ),
      ];

      expect(
        () => extractSystemInstruction(messages),
        throwsA(isA<GenkitException>()),
      );
    });
  });
}
