import 'dart:convert' show utf8;
import 'dart:io' show FileSystemException;

import 'package:crypto/crypto.dart' show sha256;
import 'package:litertlm_dart/internal_io.dart'
    show BundleToolCalling, readBundleToolCalling, runtimeLog;

/// A bundle whose tool calls LiteRT-LM renders and parses itself here,
/// beyond Gemma 4 and FunctionGemma (which go by their model type): its
/// `llm_model_type` and the sha256 of its Jinja template.
typedef NativeToolTemplate = ({
  String modelType,
  String jinjaSha256,
  String exports,
});

/// The templates whose native tool calling was run on our LiteRT-LM build
/// (macOS CPU and Metal: a call with typed arguments, its result answered,
/// parallel calls, a malformed call, tool choice none, thinking, a stopped
/// turn, history replay). A template is matched by its bytes, so a new export
/// of the same model stays on core's tools prompt until it is run. Every
/// other bundle keeps core's tools prompt and parser: no tools in its
/// template, a template that renders a `tool_response` part as nothing
/// (Qwen3 0.6B `dynamic_wi4b32`), or not run here (Gemma 3n, MiniCPM5,
/// Qwen4).
const liteRtLmNativeToolTemplates = <NativeToolTemplate>[
  (
    modelType: 'generic_model',
    jinjaSha256:
        'b56d43f976dc76e6d228bfe58f0149d7c2ba60dd1fa1b20c6f805f7ba49686b3',
    exports: 'Qwen3.5 0.8B _mixed48_h1024, _dynamic_wi8_afp32',
  ),
  (
    modelType: 'qwen2p5',
    jinjaSha256:
        '16c167641c699bda0948e9247f385adaac72ee3f969ed61d446fccd938b7c65b',
    exports: 'Qwen2.5 1.5B Instruct _q8_ekv4096',
  ),
  (
    modelType: 'lfm2',
    jinjaSha256:
        'ba91c6c8856efb9060ead3c13e6deddd5190379a82248b6a7db9a76ddf5b677a',
    exports: 'LFM2.5 1.2B Instruct and Thinking',
  ),
  (
    modelType: 'lfm2',
    jinjaSha256:
        '153fa3c9775a98047ef55c37ba5bf003fa9103de284202de5e407121b6c34a37',
    exports: 'LFM2.5 350M, LFM2 700M',
  ),
  (
    modelType: 'lfm2',
    jinjaSha256:
        'd97c44c1c72f4055c755ca3d080efe66e13d38719ee7b04d91f1c431926a4c94',
    exports: 'LFM2.5 2.6B',
  ),
];

/// Whether LiteRT-LM runs the tool calls of a bundle with [toolCalling]
/// natively here: its model type and template are one of
/// [liteRtLmNativeToolTemplates], and a `generic_model` bundle also sets the
/// `tool_call_config` its calls are parsed by.
bool bundleRunsToolsNatively(BundleToolCalling toolCalling) {
  final template = toolCalling.jinjaTemplate;
  final type = toolCalling.modelType;
  if (template == null || type == null) return false;
  if (type == 'generic_model' && !toolCalling.hasToolCallConfig) return false;
  final digest = sha256.convert(utf8.encode(template)).toString();
  return liteRtLmNativeToolTemplates.any(
    (t) => t.modelType == type && t.jinjaSha256 == digest,
  );
}

/// [bundleRunsToolsNatively] of the bundle at [modelPath]; false, with a log
/// line, when its metadata cannot be read (the model then keeps core's tools
/// prompt, as every bundle did before).
Future<bool> readBundleRunsToolsNatively(String modelPath) async {
  try {
    return bundleRunsToolsNatively(await readBundleToolCalling(modelPath));
  } on Object catch (e) {
    if (e is! FileSystemException &&
        e is! FormatException &&
        e is! RangeError) {
      rethrow;
    }
    runtimeLog(
      '[LiteRtLmEngine] tool calls go through core\'s prompt: the bundle\'s '
      'tool-calling metadata is unread: $e',
    );
    return false;
  }
}
