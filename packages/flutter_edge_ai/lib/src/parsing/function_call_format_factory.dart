import 'package:flutter_edge_ai/src/model.dart';

import 'deepseek_function_call_format.dart';
import 'function_call_format.dart';
import 'function_gemma_format.dart';
import 'json_function_call_format.dart';
import 'llama_function_call_format.dart';
import 'phi_function_call_format.dart';
import 'qwen_function_call_format.dart';
import 'sdk_passthrough_function_call_format.dart';

/// Factory for creating model-specific [FunctionCallFormat] instances.
class FunctionCallFormatFactory {
  /// [fileType] matters where one model family runs on two runtimes with
  /// different tool support. Gemma 4 and FunctionGemma on `.litertlm` go
  /// through LiteRT-LM's own data processor, which renders the declarations,
  /// parses calls into structured `tool_calls` and takes results as role
  /// `tool` — the path Google's own apps use. MediaPipe has no native tools,
  /// so on `.task` Gemma 4 gets flutter_edge_ai's JSON tools prompt and
  /// parser, and FunctionGemma keeps the text wire format flutter_edge_ai
  /// renders itself. A Gemma 4 `.bin` keeps the passthrough format: its
  /// hand-written turns would put the tools prompt in a user turn of its own.
  /// With no [fileType], Gemma 4 gets the JSON format.
  ///
  /// This is the model type's default. An engine that renders and parses a
  /// model's tools itself reports it through
  /// `ResolvedChatRequest.runtimeInjectsToolDeclarations`; the chat then reads
  /// that model's calls structurally whatever format this returns.
  static FunctionCallFormat create(
    ModelType? modelType, {
    ModelFileType? fileType,
  }) {
    return switch (modelType) {
      ModelType.functionGemma when fileType == ModelFileType.litertlm =>
        SdkPassthroughFunctionCallFormat(),
      ModelType.functionGemma => FunctionGemmaCallFormat(),
      // Gemma 4 on .litertlm: the SDK parses native <|tool_call>...<tool_call|>
      // tokens itself; chat.dart reads structured tool_calls from
      // session.lastRawResponse via SdkResponseParser. Passthrough format
      // reports "no calls in text". On .bin it is kept as it was (no tools).
      ModelType.gemma4
          when fileType == ModelFileType.litertlm ||
              fileType == ModelFileType.binary =>
        SdkPassthroughFunctionCallFormat(),
      ModelType.qwen => QwenFunctionCallFormat(),
      ModelType.qwen3 => QwenFunctionCallFormat(),
      // Qwen3.5+ emit XML tool calls; JSON parsing until a format exists.
      ModelType.qwen35 => QwenFunctionCallFormat(),
      ModelType.deepSeek => DeepSeekFunctionCallFormat(),
      ModelType.llama => LlamaFunctionCallFormat(),
      ModelType.phi => PhiFunctionCallFormat(),
      // gemmaIt, gemma4 on .task or with no file type, hammer, general, and
      // null all use JSON format
      _ => JsonFunctionCallFormat(),
    };
  }
}
