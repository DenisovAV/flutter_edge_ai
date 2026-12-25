import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/bundle_native_tools.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/chat_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal_io.dart'
    show BundleToolCalling, llmMetadataToolCalling;

/// The `LlmMetadata` sections of published bundles, read at the registry's
/// pinned revisions (test/fixtures/llm_metadata/README.md).
BundleToolCalling _fixture(String name) {
  final bytes = File(
    'test/fixtures/llm_metadata/$name.llm.pb',
  ).readAsBytesSync();
  return llmMetadataToolCalling(bytes);
}

void main() {
  group('bundles whose tools LiteRT-LM runs here', () {
    for (final (name, type) in [
      ('Qwen3.5-0.8B_mixed48_h1024', 'generic_model'),
      ('Qwen3.5-0.8B_dynamic_wi8_afp32', 'generic_model'),
      ('Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096', 'qwen2p5'),
      ('LFM2.5-1.2B-Instruct_int4_v0200', 'lfm2'),
      ('LFM2.5-1.2B-Thinking_int4_v0200', 'lfm2'),
      ('LFM2.5-350M_int4_v0200', 'lfm2'),
      ('LFM2-700M_int4_v0200', 'lfm2'),
      ('LFM2.5-2.6B_int4_v0200', 'lfm2'),
    ]) {
      test(name, () {
        final calling = _fixture(name);
        expect(calling.modelType, type);
        expect(bundleRunsToolsNatively(calling), isTrue);
      });
    }
  });

  group('bundles that keep core\'s tools prompt', () {
    test('Qwen3 0.6B dynamic_wi4b32: renders a tool result as nothing', () {
      final calling = _fixture('Qwen3-0.6B_dynamic_wi4b32_afp32');
      expect(calling.modelType, 'qwen3');
      expect(bundleRunsToolsNatively(calling), isFalse);
    });

    test('LFM2.5 230M: not on the list', () {
      final calling = _fixture('LFM2.5-230M_int4_v0200');
      expect(calling.modelType, 'lfm2');
      expect(bundleRunsToolsNatively(calling), isFalse);
    });

    test('FunctionGemma: goes by its model type, not by the list', () {
      final calling = _fixture('functiongemma-270M-it');
      expect(calling.modelType, 'function_gemma');
      expect(bundleRunsToolsNatively(calling), isFalse);
    });

    test('a generic_model template without its tool_call_config', () {
      final calling = _fixture('Qwen3.5-0.8B_mixed48_h1024');
      expect(calling.hasToolCallConfig, isTrue);
      expect(
        bundleRunsToolsNatively(
          BundleToolCalling(
            modelType: calling.modelType,
            jinjaTemplate: calling.jinjaTemplate,
          ),
        ),
        isFalse,
      );
    });

    test('a listed template under another model type', () {
      final calling = _fixture(
        'Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096',
      );
      expect(
        bundleRunsToolsNatively(
          BundleToolCalling(
            modelType: 'qwen3',
            jinjaTemplate: calling.jinjaTemplate,
          ),
        ),
        isFalse,
      );
    });

    test('a template one byte off', () {
      final calling = _fixture('LFM2.5-2.6B_int4_v0200');
      expect(
        bundleRunsToolsNatively(
          BundleToolCalling(
            modelType: 'lfm2',
            jinjaTemplate: '${calling.jinjaTemplate} ',
          ),
        ),
        isFalse,
      );
    });

    test('an unreadable file keeps the prompt', () async {
      expect(
        await readBundleRunsToolsNatively('/no/such/file.litertlm'),
        isFalse,
      );
    });
  });

  group('bundleRunsChatTools', () {
    const tool = Tool(name: 't', description: 'd');
    test('native bundle with tools under auto', () {
      expect(
        bundleRunsChatTools(
          bundleNativeTools: true,
          tools: const [tool],
          toolChoice: ToolChoice.auto,
        ),
        isTrue,
      );
    });
    test('required goes to core\'s prompt', () {
      expect(
        bundleRunsChatTools(
          bundleNativeTools: true,
          tools: const [tool],
          toolChoice: ToolChoice.required,
        ),
        isFalse,
      );
    });
    test('no tools, or not a native bundle', () {
      expect(
        bundleRunsChatTools(
          bundleNativeTools: true,
          tools: const [],
          toolChoice: ToolChoice.auto,
        ),
        isFalse,
      );
      expect(
        bundleRunsChatTools(
          bundleNativeTools: false,
          tools: const [tool],
          toolChoice: ToolChoice.auto,
        ),
        isFalse,
      );
    });
  });
}
