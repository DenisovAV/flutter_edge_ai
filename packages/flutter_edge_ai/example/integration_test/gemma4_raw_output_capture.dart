// Phase 0b — Capture raw Gemma 4 model output to verify SDK applies
// chat_template.jinja itself when tools_json is passed.
//
// What this proves:
// 1. SDK reads `tools_json` and renders `<|tool>declaration:...<tool|>` natively
//    in the prompt (we never see this Dart-side; we only see model output).
// 2. Model emits `<|tool_call>call:NAME{...}<tool_call|>` in response when
//    user asks for an action — verifying native function-calling discipline.
// 3. The exact native arguments syntax (does the model emit `<|"|>str<|"|>`?
//    plain quotes? bare keys?) — this confirms what our parser must accept.
//
// We deliberately bypass `chat.dart` (no createToolsPrompt injection) and
// drive a `LiteRtLmFfiClient` conversation directly with OpenAI Chat
// Completions JSON.
//
// Run on macOS:
//   flutter test integration_test/gemma4_raw_output_capture.dart -d macos

import 'dart:convert';
import 'dart:io';

// ignore: implementation_imports — drives litertlm's FFI client directly to capture raw model output
import 'package:litertlm_dart/internal_io.dart';
// ignore: implementation_imports — the runtime's Sampler that client takes
import 'package:litertlm_dart/internal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

import 'local_model_file_io.dart' show macosStagedFilePath;

const _sampling = Sampler(
  temperature: 0.6,
  topK: 40,
  topP: 0.95,
  randomSeed: 42,
);

String get _gemma4Path => macosStagedFilePath('gemma-4-E2B-it.litertlm')!;

/// Sends [messageJson] on a new conversation of [ffi] and returns the raw
/// response chunks. The channel filter is set as for any conversation of
/// Gemma 4 E2B on the GPU (no linear attention state).
Future<List<String>> _send(
  LiteRtLmFfiClient ffi,
  String messageJson, {
  String? toolsJson,
}) async {
  final conversation = await ffi.createConversationHandle(
    multimodalOrder: MediaOrder.imagesAudioText,
    toolsJson: toolsJson,
    sampling: _sampling,
    samplingExplicit: true,
    filterChannelContent: liteRtLmFiltersChannelContent(
      npu: false,
      linearAttentionState: false,
      hasTools: toolsJson != null,
    ),
  );
  try {
    return await conversation.chatRawMessage(messageJson).toList();
  } finally {
    await conversation.close();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Phase 0b: Gemma 4 raw output with tools_json', (t) async {
    expect(
      File(_gemma4Path).existsSync(),
      isTrue,
      reason: 'Place gemma-4-E2B-it.litertlm at $_gemma4Path',
    );

    final ffi = LiteRtLmFfiClient();
    final cacheDir = await getApplicationCacheDirectory();

    await ffi.initialize(
      modelPath: _gemma4Path,
      backend: 'gpu',
      maxTokens: 2048,
      cacheDir: cacheDir.path,
    );

    final tools = jsonEncode([
      {
        'type': 'function',
        'function': {
          'name': 'change_color',
          'description': 'Change the UI background color.',
          'parameters': {
            'type': 'object',
            'properties': {
              'color': {
                'type': 'string',
                'description': 'A color name like red, blue, green.',
              },
            },
            'required': ['color'],
          },
        },
      },
    ]);

    final messageJson = LiteRtLmFfiClient.buildMessageJson(
      'Make the background red.',
    );

    print('=== gemma4_raw_output_capture: SENDING ===');
    print('tools_json: $tools');
    print('message_json: $messageJson');

    final chunks = await _send(ffi, messageJson, toolsJson: tools);
    final raw = chunks.join();

    print('=== RAW RESPONSE (length=${raw.length}) ===');
    print(raw);
    print('=== END RAW RESPONSE ===');

    // Save for offline inspection (use sandboxed temp dir).
    final tmpDir = await getTemporaryDirectory();
    final out = File('${tmpDir.path}/gemma4_raw_output.json');
    out.writeAsStringSync(raw);
    print('Saved to ${out.path}');

    // Sanity: not empty, not error.
    expect(raw, isNotEmpty);

    // Check: SDK already returned parsed OpenAI Chat Completions JSON?
    final parsed = concatenatedJsonObjects(raw).toList();
    print(
      'parsed top-level keys: ${[for (final m in parsed) m.keys.toList()]}',
    );
    final toolCalls = [for (final m in parsed) ...?(m['tool_calls'] as List?)];
    print('tool_calls count: ${toolCalls.length}');
    if (toolCalls.isNotEmpty) {
      final fn = (toolCalls.first as Map)['function'] as Map?;
      print('tool_call name: ${fn?['name']}');
      print('tool_call arguments: ${fn?['arguments']}');
    }

    // Check raw native markers (just in case).
    final hasNativeCall =
        raw.contains('<|tool_call>') && raw.contains('<tool_call|>');
    print('contains <|tool_call>...<tool_call|>: $hasNativeCall');

    // Plain text response check.
    final content = [
      for (final m in parsed)
        if (m['content'] case final List blocks) ...blocks,
    ];
    print('plain content blocks: ${content.length}');
  }, timeout: const Timeout(Duration(minutes: 10)));

  testWidgets('Phase 0b: Gemma 4 plain text query (no tools)', (t) async {
    // Control test — without tools, output should be plain text response,
    // not tool_calls. Verifies SDK only renders <|tool>...<tool|> when
    // tools_json is present.
    final ffi = LiteRtLmFfiClient();
    final cacheDir = await getApplicationCacheDirectory();

    await ffi.initialize(
      modelPath: _gemma4Path,
      backend: 'gpu',
      maxTokens: 2048,
      cacheDir: cacheDir.path,
    );
    final messageJson = LiteRtLmFfiClient.buildMessageJson(
      'What is the capital of France?',
    );
    final chunks = await _send(ffi, messageJson);
    final raw = chunks.join();

    print('=== plain query RAW (length=${raw.length}) ===');
    print(raw);
    print('=== END plain query ===');

    expect(raw, isNotEmpty);
    expect(
      chunks
          .map(LiteRtLmFfiClient.extractTextFromResponse)
          .join()
          .contains('Paris'),
      isTrue,
      reason: 'plain text answer expected to mention Paris',
    );
  }, timeout: const Timeout(Duration(minutes: 10)));
}
