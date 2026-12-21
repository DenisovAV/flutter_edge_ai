import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:genkit/plugin.dart';

import 'flutter_edge_ai_options.dart';
import 'options_parse.dart';

/// Reads a request's model options, or throws INVALID_ARGUMENT
/// ([parseOptions]); sampling values no engine can sample with, a
/// repetitionPenalty that is not finite, and a `thinkingTokenBudget` without
/// `enableThinking: true`, are rejected as well. That `maxOutputTokens` fits the loaded model's context window is
/// checked once it is loaded ([checkMaxOutputTokens]).
Future<FlutterEdgeAiModelOptions?> parseModelOptions(
  Map<String, dynamic>? config,
) async {
  final options = await parseOptions(
    config,
    FlutterEdgeAiModelOptions.$schema,
    FlutterEdgeAiModelOptions.fromJson,
    what: 'model config',
  );
  if (options == null) return null;
  try {
    gemma.SamplingParams(
      temperature: options.temperature,
      topK: options.topK,
      topP: options.topP,
      randomSeed: options.randomSeed,
    ).validate();
  } on ArgumentError catch (e) {
    // `$e`, not e.message: the message alone does not name the option.
    throw GenkitException(
      'Invalid model config: $e',
      status: StatusCode.invalidArgument,
    );
  }
  // As core's openChat checks them, before anything loads.
  if (options.repetitionPenalty case final penalty? when !penalty.isFinite) {
    throw GenkitException(
      'Invalid model config: repetitionPenalty must be finite, not $penalty.',
      status: StatusCode.invalidArgument,
    );
  }
  if (options.thinkingTokenBudget != null && options.enableThinking != true) {
    throw GenkitException(
      'Invalid model config: thinkingTokenBudget needs enableThinking: true.',
      status: StatusCode.invalidArgument,
    );
  }
  return options;
}

/// Throws INVALID_ARGUMENT when [options]' `maxOutputTokens` is larger than
/// [maxTokens], the loaded model's context window, which holds the input and
/// the output together.
void checkMaxOutputTokens(FlutterEdgeAiModelOptions? options, int maxTokens) {
  final maxOutputTokens = options?.maxOutputTokens;
  if (maxOutputTokens != null && maxOutputTokens > maxTokens) {
    throw GenkitException(
      'Invalid model config: maxOutputTokens ($maxOutputTokens) is larger '
      'than the loaded model\'s context window ($maxTokens), which holds the '
      'input and the output together.',
      status: StatusCode.invalidArgument,
    );
  }
}
