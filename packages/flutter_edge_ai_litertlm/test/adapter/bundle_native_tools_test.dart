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

/// The measured builds: fixture name, model type, the file's size (the
/// registry's `size` of that variant).
const _measured = [
  ('Qwen3.5-0.8B_mixed48_h1024', 'generic_model', 486539264),
  ('Qwen3.5-0.8B_dynamic_wi8_afp32', 'generic_model', 790659072),
  ('Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096', 'qwen2p5', 1597922856),
  ('LFM2.5-1.2B-Instruct_int4_v0200', 'lfm2', 737427456),
  ('LFM2.5-1.2B-Thinking_int4_v0200', 'lfm2', 737427456),
  ('LFM2.5-350M_int4_v0200', 'lfm2', 248922112),
  ('LFM2-700M_int4_v0200', 'lfm2', 481968128),
  ('LFM2.5-2.6B_int4_v0200', 'lfm2', 1670201344),
];

BundleToolCalling _with(
  BundleToolCalling c, {
  String? modelType,
  String? jinjaTemplate,
  bool? hasToolCallConfig,
  bool? supportsFunctionCalling,
}) => BundleToolCalling(
  modelType: modelType ?? c.modelType,
  jinjaTemplate: jinjaTemplate ?? c.jinjaTemplate,
  hasToolCallConfig: hasToolCallConfig ?? c.hasToolCallConfig,
  supportsFunctionCalling: supportsFunctionCalling ?? c.supportsFunctionCalling,
);

void main() {
  group('bundles whose tools LiteRT-LM runs here', () {
    for (final (name, type, size) in _measured) {
      test(name, () {
        final calling = _fixture(name);
        expect(calling.modelType, type);
        expect(calling.supportsFunctionCalling, isNot(false));
        expect(bundleRunsToolsNatively(calling, size), isTrue);
      });
    }

    test('every entry is matched by a measured build, and is unique', () {
      for (final t in liteRtLmNativeToolTemplates) {
        for (final size in t.fileSizes) {
          expect(
            _measured.any(
              (m) =>
                  m.$3 == size &&
                  bundleRunsToolsNatively(_fixture(m.$1), size) &&
                  _fixture(m.$1).modelType == t.modelType,
            ),
            isTrue,
            reason: '${t.exports}: $size',
          );
        }
      }
      final keys = liteRtLmNativeToolTemplates
          .map((t) => '${t.modelType} ${t.jinjaSha256}')
          .toList();
      expect(keys.toSet().length, keys.length);
    });
  });

  group('bundles that keep core\'s tools prompt', () {
    test('Qwen3 0.6B dynamic_wi4b32: renders a tool result as nothing', () {
      final calling = _fixture('Qwen3-0.6B_dynamic_wi4b32_afp32');
      expect(calling.modelType, 'qwen3');
      expect(bundleRunsToolsNatively(calling, 344671744), isFalse);
    });

    test('LFM2.5 230M: not on the list', () {
      final calling = _fixture('LFM2.5-230M_int4_v0200');
      expect(calling.modelType, 'lfm2');
      expect(bundleRunsToolsNatively(calling, 176756720), isFalse);
    });

    test('a bundle without a template (FunctionGemma 270M: its model type '
        'decides, not the list)', () {
      final calling = _fixture('functiongemma-270M-it');
      expect(calling.modelType, 'function_gemma');
      expect(calling.jinjaTemplate, isNull);
      expect(bundleRunsToolsNatively(calling, 0), isFalse);
    });

    test('another build with a listed template (LFM2.5 1.2B Instruct '
        'int8_v0200) is not run, so not native', () {
      final calling = _fixture('LFM2.5-1.2B-Instruct_int4_v0200');
      expect(bundleRunsToolsNatively(calling, 1248985088), isFalse);
    });

    test('supports_function_calling: false vetoes a listed build', () {
      final calling = _fixture('LFM2.5-350M_int4_v0200');
      expect(
        bundleRunsToolsNatively(
          _with(calling, supportsFunctionCalling: false),
          248922112,
        ),
        isFalse,
      );
      expect(
        bundleRunsToolsNatively(
          _with(calling, supportsFunctionCalling: true),
          248922112,
        ),
        isTrue,
      );
    });

    test('a generic_model template without its tool_call_config', () {
      final calling = _fixture('Qwen3.5-0.8B_mixed48_h1024');
      expect(calling.hasToolCallConfig, isTrue);
      expect(
        bundleRunsToolsNatively(
          _with(calling, hasToolCallConfig: false),
          486539264,
        ),
        isFalse,
      );
    });

    test('a listed template under another model type', () {
      final calling = _fixture(
        'Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096',
      );
      expect(
        bundleRunsToolsNatively(_with(calling, modelType: 'qwen3'), 1597922856),
        isFalse,
      );
    });

    test('a template one byte off', () {
      final calling = _fixture('LFM2.5-2.6B_int4_v0200');
      expect(
        bundleRunsToolsNatively(
          _with(calling, jinjaTemplate: '${calling.jinjaTemplate} '),
          1670201344,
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

    test('a file that is not a bundle keeps the prompt', () async {
      final dir = Directory.systemTemp.createTempSync('b111_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/garbage.litertlm')
        ..writeAsBytesSync(List.filled(32, 0x5a));
      expect(await readBundleRunsToolsNatively(f.path), isFalse);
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
