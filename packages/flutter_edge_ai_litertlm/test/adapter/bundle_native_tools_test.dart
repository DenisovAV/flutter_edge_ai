import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;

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

/// The container header of a published bundle (`<name>.header`: its bytes
/// up to the header end, at the same revisions), hashed as the engine hashes
/// it.
String _header(String name) => sha256
    .convert(File('test/fixtures/llm_metadata/$name.header').readAsBytesSync())
    .toString();

/// The measured builds: fixture name and model type.
const _measured = [
  ('Qwen3.5-0.8B_mixed48_h1024', 'generic_model'),
  ('Qwen3.5-0.8B_dynamic_wi8_afp32', 'generic_model'),
  ('Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096', 'qwen2p5'),
  ('LFM2.5-1.2B-Instruct_int4_v0200', 'lfm2'),
  ('LFM2.5-1.2B-Thinking_int4_v0200', 'lfm2'),
  ('LFM2.5-350M_int4_v0200', 'lfm2'),
  ('LFM2-700M_int4_v0200', 'lfm2'),
  ('LFM2.5-2.6B_int4_v0200', 'lfm2'),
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
    for (final (name, type) in _measured) {
      test(name, () {
        final calling = _fixture(name);
        expect(calling.modelType, type);
        expect(calling.supportsFunctionCalling, isNot(false));
        expect(bundleRunsToolsNatively(calling, _header(name)), isTrue);
      });
    }

    test('every entry is matched by a measured build, and is unique', () {
      for (final t in liteRtLmNativeToolTemplates) {
        for (final header in t.headerSha256s) {
          expect(
            _measured.any(
              (m) =>
                  _header(m.$1) == header &&
                  bundleRunsToolsNatively(_fixture(m.$1), header) &&
                  _fixture(m.$1).modelType == t.modelType,
            ),
            isTrue,
            reason: '${t.exports}: $header',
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
      expect(bundleRunsToolsNatively(calling, ''), isFalse);
    });

    test('LFM2.5 230M: not on the list', () {
      final calling = _fixture('LFM2.5-230M_int4_v0200');
      expect(calling.modelType, 'lfm2');
      expect(bundleRunsToolsNatively(calling, ''), isFalse);
    });

    test('a bundle without a template (FunctionGemma 270M: its model type '
        'decides, not the list)', () {
      final calling = _fixture('functiongemma-270M-it');
      expect(calling.modelType, 'function_gemma');
      expect(calling.jinjaTemplate, isNull);
      expect(bundleRunsToolsNatively(calling, ''), isFalse);
    });

    test('another build with the same template and size (LFM2.5 1.2B JP '
        'int4_v0200) is not run, so not native', () {
      // Its LlmMetadata is byte for byte the Instruct build's.
      final calling = _fixture('LFM2.5-1.2B-Instruct_int4_v0200');
      expect(
        bundleRunsToolsNatively(calling, _header('LFM2.5-1.2B-JP_int4_v0200')),
        isFalse,
      );
    });

    test('the header hash is the one of the file on disk', () async {
      final dir = Directory.systemTemp.createTempSync('b111_');
      addTearDown(() => dir.deleteSync(recursive: true));
      const name = 'LFM2.5-350M_int4_v0200';
      final header = File(
        'test/fixtures/llm_metadata/$name.header',
      ).readAsBytesSync();
      final f = File('${dir.path}/$name.litertlm')
        ..writeAsBytesSync([...header, ...List.filled(64, 0)]);
      expect(await bundleHeaderSha256(f.path), _header(name));
    });

    test('supports_function_calling: false vetoes a listed build', () {
      final calling = _fixture('LFM2.5-350M_int4_v0200');
      expect(
        bundleRunsToolsNatively(
          _with(calling, supportsFunctionCalling: false),
          _header('LFM2.5-350M_int4_v0200'),
        ),
        isFalse,
      );
      expect(
        bundleRunsToolsNatively(
          _with(calling, supportsFunctionCalling: true),
          _header('LFM2.5-350M_int4_v0200'),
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
          _header('Qwen3.5-0.8B_mixed48_h1024'),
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
          _with(calling, modelType: 'qwen3'),
          _header('Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096'),
        ),
        isFalse,
      );
    });

    test('a template one byte off', () {
      final calling = _fixture('LFM2.5-2.6B_int4_v0200');
      expect(
        bundleRunsToolsNatively(
          _with(calling, jinjaTemplate: '${calling.jinjaTemplate} '),
          _header('LFM2.5-2.6B_int4_v0200'),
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
