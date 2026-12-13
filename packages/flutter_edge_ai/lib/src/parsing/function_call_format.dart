import 'package:flutter_edge_ai/src/model_response.dart';

/// Strategy interface for model-specific function call parsing.
///
/// Each model family uses a different format for tool/function calls.
/// Implementations handle detection, completion checking, and parsing
/// for their specific format.
abstract class FunctionCallFormat {
  /// Whether the runtime/SDK injects the tool declarations itself, so
  /// [InferenceChat] must NOT weave its own tools prompt into the text (that
  /// would double-wrap the declarations). Defaults to `false` (text-stream
  /// formats rely on the Dart-side prompt); the SDK-passthrough format overrides
  /// it to `true`. Independent of [parseAll]/[parse]: a format can have its
  /// declarations runtime-injected yet still surface calls in the text stream.
  bool get runtimeInjectsToolDeclarations => false;

  /// Check if buffer starts with a function call indicator.
  bool isFunctionCallStart(String buffer);

  /// The tags that open a call anywhere in a reply, for a format whose
  /// [isFunctionCallStart] looks for its tag anywhere in the buffer (a
  /// special token the model emits on its own). The chat's blocking path
  /// splits a reply's narration from its call at the first of them. Empty
  /// for formats whose call starts the buffer.
  List<String> get callStartTags => const [];

  /// Check if buffer content is definitely plain text (not a function call).
  bool isDefinitelyText(String buffer);

  /// Check if the function call structure is complete and ready to parse.
  bool isFunctionCallComplete(String buffer);

  /// [isFunctionCallComplete] when the stream has ended, so [buffer] is all
  /// the call there will be. Defaults to [isFunctionCallComplete]; a format
  /// that waits for an end marker that may never be streamed says true here.
  bool isFunctionCallCompleteAtEnd(String buffer) =>
      isFunctionCallComplete(buffer);

  /// Whether a call [buffer] has started is decided only at its end marker
  /// or at the end of the stream, however long it grows: the chat's
  /// `maxFunctionBufferLength` flush does not apply to it. Defaults to false.
  bool holdsUntilEnd(String buffer) => false;

  /// Parse a single function call from text.
  /// Returns null if not a valid function call.
  FunctionCallResponse? parse(String text);

  /// Parse all function calls from text (for parallel tool calls).
  /// Default implementation delegates to [parse] for single call.
  List<FunctionCallResponse> parseAll(String text) {
    final result = parse(text);
    return result != null ? [result] : [];
  }
}
