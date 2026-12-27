import 'dart:convert' show utf8;
import 'dart:io' show File, FileSystemException;

import 'package:crypto/crypto.dart' show sha256;
import 'package:litertlm_dart/internal_io.dart'
    show
        BundleToolCalling,
        litertlmHeaderEnd,
        readBundleToolCalling,
        runtimeLog;

/// A bundle whose tool calls LiteRT-LM renders and parses itself here,
/// beyond Gemma 4 and FunctionGemma (which go by their model type): its
/// `llm_model_type`, the sha256 of its Jinja template's UTF-8, and the
/// sha256 of the container header (the 32-byte preamble and the header
/// flatbuffer: section offsets and stamps) of each measured file that
/// carries them ([headerSha256s]).
typedef NativeToolTemplate = ({
  String modelType,
  String jinjaSha256,
  Set<String> headerSha256s,
  String exports,
});

/// The builds whose native tool calling was run on our LiteRT-LM build
/// (macOS CPU and Metal: a call with typed arguments, its result answered,
/// parallel calls, a malformed call, tool choice none, thinking, a stopped
/// turn, history replay). A build is matched by its model type, its template
/// and its container header, so another export of the same model (another
/// quantization, an NPU build, a fine-tune of the same size such as LFM2.5
/// 1.2B JP) stays on core's tools prompt until it is run, even when it
/// carries the same template. Every other bundle keeps core's
/// tools prompt and parser: no tools in its template, a template that renders
/// a `tool_response` part as nothing (Qwen3 0.6B `dynamic_wi4b32`), or not
/// run here (Gemma 3n, MiniCPM5, Qwen4).
const liteRtLmNativeToolTemplates = <NativeToolTemplate>[
  (
    modelType: 'generic_model',
    jinjaSha256:
        'b56d43f976dc76e6d228bfe58f0149d7c2ba60dd1fa1b20c6f805f7ba49686b3',
    headerSha256s: {
      'baeb37dbd321c7630a02a3ef83d82d4a72ebfcbb70bba7493ab36cf0d940ca8c',
      '0ec8213b402e21b183e52b089efcd7b4bafb2c1508de2d036f5e6eefded490d0',
    },
    exports: 'Qwen3.5 0.8B _mixed48_h1024, _dynamic_wi8_afp32',
  ),
  (
    modelType: 'qwen2p5',
    jinjaSha256:
        '16c167641c699bda0948e9247f385adaac72ee3f969ed61d446fccd938b7c65b',
    headerSha256s: {
      'a4007b915da50712ed86e26984f7e745bea6e7b3d8055567da5222ef1ab1ec96',
    },
    exports: 'Qwen2.5 1.5B Instruct _multi-prefill-seq_q8_ekv4096',
  ),
  (
    modelType: 'lfm2',
    jinjaSha256:
        'ba91c6c8856efb9060ead3c13e6deddd5190379a82248b6a7db9a76ddf5b677a',
    headerSha256s: {
      '5a21e5538e154acde6f9e3b5729d2ddb0b863461dc17dc482fe864d371bcf726',
      'd8c07fb54b0817a536a56a30409569eeb5abe63ec7ecbc57e4bda9121b32236d',
    },
    exports: 'LFM2.5 1.2B Instruct and Thinking _int4_v0200',
  ),
  (
    modelType: 'lfm2',
    jinjaSha256:
        '153fa3c9775a98047ef55c37ba5bf003fa9103de284202de5e407121b6c34a37',
    headerSha256s: {
      '5cbfc5058e1032d4fa3fcc8e9598dbd5e9e9471d294cf4fccc5a863c560fd086',
      '71c4e563862746e128e7b81709648c90e254db448a45106edfcbf7267a6d8c77',
    },
    exports: 'LFM2.5 350M, LFM2 700M _int4_v0200',
  ),
  (
    modelType: 'lfm2',
    jinjaSha256:
        'd97c44c1c72f4055c755ca3d080efe66e13d38719ee7b04d91f1c431926a4c94',
    headerSha256s: {
      '3da0b047183b2ee0bb93631de72e8dfbbcd134df012638675ac154333b196631',
    },
    exports: 'LFM2.5 2.6B _int4_v0200',
  ),
];

/// Whether LiteRT-LM runs the tool calls of a bundle with [toolCalling],
/// whose container header hashes to [headerSha256], natively here: its model
/// type, template and header are one of [liteRtLmNativeToolTemplates], a `generic_model` bundle
/// also sets the `tool_call_config` its calls are parsed by, and the bundle
/// does not say `supports_function_calling: false`.
bool bundleRunsToolsNatively(
  BundleToolCalling toolCalling,
  String headerSha256,
) {
  final template = toolCalling.jinjaTemplate;
  final type = toolCalling.modelType;
  if (template == null || type == null) return false;
  if (toolCalling.supportsFunctionCalling == false) return false;
  if (type == 'generic_model' && !toolCalling.hasToolCallConfig) return false;
  final digest = sha256.convert(utf8.encode(template)).toString();
  return liteRtLmNativeToolTemplates.any(
    (t) =>
        t.modelType == type &&
        t.jinjaSha256 == digest &&
        t.headerSha256s.contains(headerSha256),
  );
}

/// [bundleRunsToolsNatively] of the bundle at [modelPath]; false, with a
/// WARNING printed in every build, when its metadata cannot be read (the
/// model then keeps core's tools prompt, as every bundle did before).
Future<bool> readBundleRunsToolsNatively(String modelPath) async {
  try {
    return bundleRunsToolsNatively(
      await readBundleToolCalling(modelPath),
      await bundleHeaderSha256(modelPath),
    );
  } on FileSystemException catch (e) {
    _noteUnread(e);
  } on FormatException catch (e) {
    _noteUnread(e);
  } on RangeError catch (e) {
    _noteUnread(e);
  }
  return false;
}

/// The sha256 of the container header of the bundle at [modelPath]: its
/// 32-byte preamble and header flatbuffer, up to [litertlmHeaderEnd].
Future<String> bundleHeaderSha256(String modelPath) async {
  final file = await File(modelPath).open();
  try {
    final preamble = await file.read(32);
    final end = litertlmHeaderEnd(preamble);
    await file.setPosition(0);
    final header = await file.read(end);
    if (header.length != end) {
      throw FormatException('the .litertlm header ends past the file ($end)');
    }
    return sha256.convert(header).toString();
  } finally {
    await file.close();
  }
}

// Printed, not runtimeLog'd: a release build is where tool calls that go
// through core's prompt instead of the runtime are reported, and runtimeLog
// is silent there.
void _noteUnread(Object e) {
  final first = '$e'.split('\n').first;
  // ignore: avoid_print
  print(
    '[flutter_edge_ai_litertlm] WARNING: tool calls go through core\'s '
    'prompt: the bundle\'s tool-calling metadata could not be read: $first',
  );
  runtimeLog('[LiteRtLmEngine] tool-calling metadata unread: $e');
}
